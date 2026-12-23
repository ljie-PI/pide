local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local helpers = dofile(tests_dir .. "/helpers.lua")

local comment_delivery = require("pide.comments.delivery")
local comment_dock_format = require("pide.comments.dock_format")
local comment_format = require("pide.comments.format")
local comment_origin = require("pide.comments.origin")
local comment_protocol = require("pide.comments.protocol")
local comment_relocate = require("pide.comments.relocate")
local comment_state = require("pide.comments.state")
local comment_store = require("pide.comments.store")
local util = require("pide.util")

local assert_eq = helpers.assert_eq
local assert_contains = helpers.assert_contains

local suite = helpers.new_suite("comments unit")
local test = suite.test

local SHA_1 = "1111111111111111111111111111111111111111"
local ORIGIN_A = { project_id = "/repos/a/.git", root = "/repos/a" }
local ORIGIN_B = { project_id = "/repos/b/.git", root = "/repos/b" }

local function make_comment(overrides)
  local lines = {
    "local a = 1",
    "local b = 2",
    "local c = 3",
    "return a + b + c",
  }
  local quote = "local b = 2"
  local hash = vim.fn.sha256(quote)
  local range = { start_line = 2, end_line = 2 }
  local base = {
    id = "C-1",
    workspace_id = "ws-a",
    source_origin = vim.deepcopy(ORIGIN_A),
    file = "app.lua",
    source_type = "file",
    side = "modified",
    base_ref = SHA_1,
    range = vim.deepcopy(range),
    orig_range = vim.deepcopy(range),
    quote = quote,
    hash = hash,
    snapshot = {
      quote = quote,
      hash = hash,
      range = vim.deepcopy(range),
    },
    basis = table.concat(lines, "\n") .. "\n",
    anchor = "anchored",
    persisted = "draft",
    confirmation = nil,
    messages = { { role = "user", text = "Rename b to count", ts = 100 } },
    draft_follow_up = nil,
    selected = true,
  }
  return vim.tbl_deep_extend("force", base, overrides or {})
end

local function make_mem_ws(read_fn)
  return {
    id = "ws-mem",
    project_id = "/repos/a/.git",
    root = "/repos/a",
    store = {
      read_json = read_fn,
    },
  }
end

-- format.lua

test(
  "format_range and format_location format single and multi-line modified/base locations",
  function()
    assert_eq(comment_format.format_range({ start_line = 5, end_line = 5 }), "5")
    assert_eq(comment_format.format_range({ start_line = 2, end_line = 4 }), "2-4")
    assert_eq(
      comment_format.format_location("app.lua", "modified", { start_line = 2, end_line = 4 }),
      "app.lua:2-4"
    )
    assert_eq(
      comment_format.format_location("app.lua", "base", { start_line = 3, end_line = 3 }),
      "Base:app.lua:3"
    )
  end
)

test("format_status derives lifecycle labels and appends non-anchored states", function()
  assert_eq(comment_format.format_status(make_comment()), "Draft")
  assert_eq(
    comment_format.format_status(make_comment({ anchor = "outdated" })),
    "Draft · outdated"
  )
  assert_eq(
    comment_format.format_status(make_comment({ persisted = "sent", confirmation = "resolved" })),
    "Resolved"
  )
  assert_eq(comment_format.format_status(make_comment({ persisted = "dismissed" })), "Dismissed")
  assert_eq(
    comment_format.format_status(make_comment({ persisted = "sent", queued = true })),
    "Queued"
  )
  assert_eq(
    comment_format.format_status(
      make_comment({ persisted = "sent", processing = true, anchor = "moved" })
    ),
    "Processing · moved"
  )
  assert_eq(
    comment_format.format_status(make_comment({ persisted = "sent", confirmation = "pending" })),
    "Pending"
  )
end)

test("format_view_lines places resolved notice below header and switches footer", function()
  local c = make_comment({
    persisted = "sent",
    confirmation = "resolved",
    target_label = "Refactor",
    draft_follow_up = "Check edge cases",
  })
  local lines = comment_format.format_view_lines(c)
  local joined = table.concat(lines, "\n")

  assert_contains(lines[1], "[C-1] app.lua:2 (modified) · Resolved · Refactor")
  assert_eq(lines[2], comment_format.RESOLVED_NOTICE)
  assert_contains(joined, "Draft follow-up (preserved, reopen to edit/send):")
  assert_contains(joined, "  Check edge cases")
  assert_eq(comment_format.format_view_footer(c), comment_format.RESOLVED_VIEW_FOOTER)
  assert_eq(comment_format.format_view_footer(make_comment()), comment_format.VIEW_FOOTER)
end)

test(
  "format_view_lines renders unverified notice, worktree banner, and PR remote source",
  function()
    local c = make_comment({
      origin = "pr_review",
      persisted = "sent",
      confirmation = "pending",
      reply_notice = { reason = "partial_reply", text = "Omitted comment" },
      review_closure = {
        cross_workspace = true,
        execution_workspace_name = "wt-fix",
        execution_branch = "pide/fix",
      },
      remote = {
        repo = "org/demo",
        pr_number = 12,
        author = "alice",
        thread_resolved = false,
        url = "https://github.com/org/demo/pull/12#r1",
        body = "Handle nil case",
      },
      messages = { { role = "agent", text = "Fixed", turn_ref = "th-1:e2" } },
    })
    local joined = table.concat(comment_format.format_view_lines(c), "\n")

    assert_contains(joined, "Unverified: Omitted comment")
    assert_contains(joined, "Worktree: wt-fix (pide/fix)")
    assert_contains(joined, "PR Review: org/demo#12 · @alice · thread unresolved (local-only)")
    assert_contains(joined, "PR URL: https://github.com/org/demo/pull/12#r1")
    assert_contains(joined, "Agent (th-1:e2):")
  end
)

test("clamp_float_geometry clamps single and stacked history boxes within viewport", function()
  local single = comment_format.clamp_float_geometry({
    win_width = 80,
    win_height = 20,
    screen_cols = 100,
    screen_lines = 24,
    cursor_winline = 18,
    lines = { "a", "b", "c", "d" },
  })
  assert_eq(single.width, 56)
  assert_eq(single.height, 4)
  assert(single.row < 18, "float near bottom should flip above cursor")

  local stacked = comment_format.clamp_float_geometry({
    win_width = 60,
    win_height = 10,
    screen_cols = 80,
    screen_lines = 12,
    cursor_winline = 2,
    lines = { "draft" },
    history_lines = { "h1", "h2", "h3", "h4", "h5", "h6" },
  })
  assert(stacked.history_height >= 1)
  assert(stacked.editor_height >= 1)
  assert_eq(stacked.editor_row, stacked.history_row + stacked.history_height + 2)
end)

-- dock_format.lua

test(
  "dock_format.derive_status_badge follows precedence across runtime and draft states",
  function()
    assert_eq(comment_dock_format.derive_status_badge(make_comment(), "processing"), "Draft")
    assert_eq(
      comment_dock_format.derive_status_badge(
        make_comment({ persisted = "sent", confirmation = "resolved" }),
        "queued"
      ),
      "Resolved"
    )
    assert_eq(
      comment_dock_format.derive_status_badge(make_comment({ persisted = "sent" }), "queued"),
      "Queued"
    )
    assert_eq(
      comment_dock_format.derive_status_badge(make_comment({ persisted = "sent" }), "processing"),
      "Processing"
    )
    assert_eq(
      comment_dock_format.derive_status_badge(
        make_comment({ persisted = "sent", draft_follow_up = "Check nil" }),
        nil
      ),
      "Follow-up"
    )
    assert_eq(
      comment_dock_format.derive_status_badge(make_comment({ persisted = "sent" }), nil),
      "Pending"
    )
  end
)

test("dock_format.render hides comment IDs, preserves trailing tags, and reports spans", function()
  local c1 = make_comment({
    id = "C-1",
    file = "very/deeply/nested/module/path/controller.lua",
    anchor = "outdated",
    persisted = "sent",
    confirmation = "pending",
    messages = {
      { role = "user", text = "First question" },
      { role = "agent", text = "First answer" },
    },
    draft_follow_up = "Second question",
    selected = true,
  })
  local lines, spans = comment_dock_format.render({
    comments = { c1 },
    target_label = "MainThread",
    width = 48,
    is_sendable = comment_state.is_sendable,
    runtime_status = function()
      return nil
    end,
  })
  local joined = table.concat(lines, "\n")

  assert_eq(joined:find("C-1", 1, true), nil)
  assert_contains(joined, "Selected: 1")
  assert_contains(joined, "[x] [Follow-up] Mod:L2")
  assert_contains(joined, "· 2 turns · !outdated")
  assert_contains(joined, "Follow-up: Second question")
  assert_contains(joined, "Agent: First answer")
  assert_eq(#spans, 1)
  assert_eq(spans[1].id, "C-1")
  assert(spans[1].end_row > spans[1].start_row)
end)

test(
  "dock_format.render handles empty list, PR remote source, and hides unverified when resolved",
  function()
    local empty_lines, empty_spans = comment_dock_format.render({
      comments = {},
      target_label = "Active Thread",
      width = 42,
      is_sendable = comment_state.is_sendable,
      runtime_status = function()
        return nil
      end,
    })
    assert_eq(#empty_spans, 0)
    assert_contains(table.concat(empty_lines, "\n"), "(no comments)")

    local pr_resolved = make_comment({
      id = "C-7",
      origin = "pr_review",
      persisted = "sent",
      confirmation = "resolved",
      selected = false,
      messages = {},
      reply_notice = { reason = "partial_reply", text = "Hidden once resolved" },
      remote = { pr_number = 9, author = "bob", body = "Check bounds" },
    })
    local lines = comment_dock_format.render({
      comments = { pr_resolved },
      target_label = "T",
      width = 50,
      is_sendable = comment_state.is_sendable,
      runtime_status = function()
        return nil
      end,
    })
    local joined = table.concat(lines, "\n")
    assert_contains(joined, "PR #9 @bob: Check bounds")
    assert_eq(joined:find("     User:", 1, true), nil)
    assert_eq(joined:find("! Unverified:", 1, true), nil)
  end
)

-- origin.lua

test(
  "origin.normalize_origin and composite keys distinguish identical IDs across origins",
  function()
    assert_eq(comment_origin.normalize_origin(nil), nil)
    assert_eq(comment_origin.normalize_origin(vim.NIL), nil)
    assert_eq(comment_origin.normalize_origin({ invalid = true }), nil)

    local norm_a = assert(comment_origin.normalize_origin(ORIGIN_A))
    assert_eq(norm_a.root, "/repos/a")
    assert(comment_origin.origin_key(ORIGIN_A) ~= comment_origin.origin_key(ORIGIN_B))
    assert(
      comment_origin.comment_key(ORIGIN_A, "C-1") ~= comment_origin.comment_key(ORIGIN_B, "C-1")
    )
    assert_eq(comment_origin.comment_key(ORIGIN_A, ""), nil)
  end
)

test("origin.build_dispatch_records deduplicates per-origin while keeping colliding IDs", function()
  local ca1 = make_comment({ id = "C-1", source_origin = ORIGIN_A })
  local ca1_dup = make_comment({ id = "C-1", source_origin = ORIGIN_A })
  local cb1 = make_comment({
    id = "C-1",
    workspace_id = "ws-b",
    source_origin = ORIGIN_B,
    persisted = "sent",
    draft_follow_up = "Follow-up B",
  })

  local ids, dispatches = comment_origin.build_dispatch_records({ ca1, ca1_dup, cb1 })
  assert_eq(ids, { "C-1", "C-1" })
  assert_eq(#dispatches, 2)
  assert_eq(dispatches[1].mode, "initial")
  assert_eq(dispatches[1].prev_text, "Rename b to count")
  assert_eq(dispatches[2].mode, "follow_up")
  assert_eq(dispatches[2].prev_text, "Follow-up B")
end)

test(
  "origin.split_batches_by_origin keeps non-colliding comments together and splits collisions",
  function()
    local ca1 = make_comment({ id = "C-1", source_origin = ORIGIN_A })
    local ca2 = make_comment({ id = "C-2", source_origin = ORIGIN_A })
    local cb1 = make_comment({ id = "C-1", workspace_id = "ws-b", source_origin = ORIGIN_B })

    assert_eq(comment_origin.split_batches_by_origin({}), {})

    local unsplit = comment_origin.split_batches_by_origin({ ca1, ca2 })
    assert_eq(#unsplit, 1)
    assert_eq(#unsplit[1], 2)

    local split = comment_origin.split_batches_by_origin({ ca1, ca1, cb1, ca2 })
    assert_eq(#split, 2)
    assert_eq(#split[1], 2)
    assert_eq(split[1][1].id, "C-1")
    assert_eq(split[1][2].id, "C-2")
    assert_eq(#split[2], 1)
    assert_eq(split[2][1].source_origin.root, "/repos/b")
  end
)

test(
  "origin.resolve_dispatch_origin validates explicit, unverified, and fallback origins",
  function()
    local ok_explicit, err_explicit =
      comment_origin.resolve_dispatch_origin({ id = "C-1", source_origin = ORIGIN_B }, ORIGIN_A)
    assert_eq(err_explicit, nil)
    assert_eq(ok_explicit.root, "/repos/b")

    local unv, unv_err = comment_origin.resolve_dispatch_origin(
      { id = "C-1", origin_unverified = true, source_origin = ORIGIN_A },
      ORIGIN_A
    )
    assert_eq(unv, nil)
    assert_eq(unv_err, "unverified_origin")

    local bad_orig, bad_err =
      comment_origin.resolve_dispatch_origin({ id = "C-1", source_origin = { bad = 1 } }, ORIGIN_A)
    assert_eq(bad_orig, nil)
    assert_eq(bad_err, "invalid_origin")

    local fb, fb_err = comment_origin.resolve_dispatch_origin({ id = "C-1" }, ORIGIN_A)
    assert_eq(fb_err, nil)
    assert_eq(fb.root, "/repos/a")

    local mismatch, mm_err =
      comment_origin.resolve_dispatch_origin({ id = "C-1", ws_id = "ws-other" }, ORIGIN_A)
    assert_eq(mismatch, nil)
    assert_eq(mm_err, "unverified_origin")
  end
)

-- protocol.lua

test("protocol.build_dedupe_key is order-independent and distinguishes twin origins", function()
  local ca1 = make_comment({ id = "C-1", source_origin = ORIGIN_A })
  local ca2 = make_comment({ id = "C-2", source_origin = ORIGIN_A, file = "helper.lua" })
  local cb1 = make_comment({ id = "C-1", workspace_id = "ws-b", source_origin = ORIGIN_B })

  assert_eq(
    comment_protocol.build_dedupe_key("th-1", { ca1, ca2 }),
    comment_protocol.build_dedupe_key("th-1", { ca2, ca1 })
  )
  assert(
    comment_protocol.build_dedupe_key("th-1", { ca1 })
      ~= comment_protocol.build_dedupe_key("th-1", { cb1 })
  )
end)

test(
  "protocol.format_batch_prompt omits prior context on same thread and includes on new thread",
  function()
    local c = make_comment({
      persisted = "sent",
      target_thread_id = "th-1",
      messages = {
        { role = "user", text = "ROUND_ONE_Q" },
        { role = "agent", text = "ROUND_ONE_A" },
      },
      draft_follow_up = "ROUND_TWO_Q",
    })

    local same = comment_protocol.format_batch_prompt({ c }, { id = "th-1" })
    assert_contains(same, "Follow-up: ROUND_TWO_Q")
    assert_eq(same:find("Prior context:", 1, true), nil)
    assert_eq(same:find("ROUND_ONE_Q", 1, true), nil)

    local diff = comment_protocol.format_batch_prompt({ c }, { id = "th-2" })
    assert_contains(diff, "Prior context:")
    assert_contains(diff, "ROUND_ONE_Q")
    assert_contains(diff, "ROUND_ONE_A")

    local reviewer_c = make_comment({
      origin = "reviewer",
      persisted = "sent",
      target_thread_id = "th-1",
      messages = { { role = "agent", text = "REVIEWER_FINDING" } },
      draft_follow_up = "Explain finding",
    })
    local rev_same = comment_protocol.format_batch_prompt({ reviewer_c }, { id = "th-1" })
    assert_contains(rev_same, "Prior context:")
    assert_contains(rev_same, "REVIEWER_FINDING")
  end
)

test(
  "protocol.parse_comment_replies handles formatted headers, UTF-8 lead bytes, and unknown tags",
  function()
    local reply = table.concat({
      "Intro prose mentioning [C-2] inline should not split.",
      "### [C-1]",
      "Renamed local variable.",
      "Added nil guard.",
      "**[C-99]**: Unrelated tag closes C-1.",
      "Should not leak into C-1 or C-2.",
      "- [C-2]：→ Extracted helper cleanly.",
    }, "\n")

    local parsed, matched, meta = comment_protocol.parse_comment_replies(
      reply,
      { "C-1", "C-2", "C-3" },
      { thread_label = "Thread #1" }
    )
    assert_eq(matched["C-1"], true)
    assert_eq(parsed["C-1"], "Renamed local variable.\nAdded nil guard.")
    assert_eq(matched["C-2"], true)
    assert_eq(parsed["C-2"], "→ Extracted helper cleanly.")
    assert_eq(matched["C-3"], false)
    assert_eq(parsed["C-3"], nil)
    assert_eq(meta.untagged, false)
  end
)

test(
  "protocol.parse_comment_replies rejects duplicate tags while keeping valid siblings",
  function()
    local parsed, matched, meta = comment_protocol.parse_comment_replies(
      "[C-1] First\n[C-1] Second\n[C-2] Valid sibling",
      { "C-1", "C-2" },
      { thread_label = "Thread #1" }
    )
    assert_eq(matched["C-1"], false)
    assert_eq(parsed["C-1"], nil)
    assert_eq(meta.duplicate_ids["C-1"], true)
    assert_eq(matched["C-2"], true)
    assert_eq(parsed["C-2"], "Valid sibling")
  end
)

test(
  "protocol.parse_comment_replies falls back to concise summary on untagged or empty reply",
  function()
    local parsed, matched, meta = comment_protocol.parse_comment_replies(
      "Plain summary without tags.",
      { "C-1", "C-2" },
      { thread_label = "Thread #1" }
    )
    assert_eq(meta.untagged, true)
    assert_eq(matched["C-1"], false)
    assert_contains(parsed["C-1"], "Plain summary without tags.")
    assert_contains(parsed["C-1"], "[Thread #1]")
    assert_eq(parsed["C-2"], parsed["C-1"])

    local empty_parsed = comment_protocol.parse_comment_replies("", { "C-1" })
    assert_eq(empty_parsed["C-1"], "Agent completed turn")
  end
)

test(
  "protocol.parse_turn_comment_refs prevents cross-origin phantom and unverified fallback refs",
  function()
    local cross_refs = comment_protocol.parse_turn_comment_refs({
      comment_ids = { "C-1" },
      comment_dispatches = { { id = "C-1", source_origin = ORIGIN_B } },
    }, ORIGIN_A)
    assert_eq(#cross_refs, 1)
    assert_eq(cross_refs[1].source_origin.root, "/repos/b")

    local unv_refs = comment_protocol.parse_turn_comment_refs({
      comment_ids = { "C-1" },
      comment_dispatches = { { id = "C-1", origin_unverified = true } },
    }, ORIGIN_A)
    assert_eq(#unv_refs, 1)
    assert_eq(unv_refs[1].source_origin, nil)
    assert_eq(unv_refs[1].origin_unverified, true)

    local dual_refs = comment_protocol.parse_turn_comment_refs({
      comment_dispatches = {
        { id = "C-1", source_origin = ORIGIN_A },
        { id = "C-1", source_origin = ORIGIN_B },
      },
    }, ORIGIN_A)
    assert_eq(#dual_refs, 2)
  end
)

-- delivery.lua

test(
  "delivery.build_reply_notice formats thread/subagent reasons and ambiguous fallback",
  function()
    local partial =
      comment_delivery.build_reply_notice("partial_reply", "C-1", "th-1", "d-1", { ts = 5 })
    assert_eq(partial.reason, "partial_reply")
    assert_contains(partial.text, "Reply omitted")
    assert_contains(partial.text, "Thread")
    assert_eq(partial.ts, 5)

    local dup_sub = comment_delivery.build_reply_notice(
      "duplicate_tag",
      "C-2",
      "th-2",
      "r-1",
      { subagent = true, ts = 6 }
    )
    assert_eq(dup_sub.reason, "duplicate_tag")
    assert_contains(dup_sub.text, "Subagent reply")
    assert_contains(dup_sub.text, "[C-2]")
    assert_contains(dup_sub.text, "child thread")

    local fallback = comment_delivery.build_reply_notice("mystery", "C-3", "th-3", "d-3")
    assert_eq(fallback.reason, "ambiguous")
    assert_contains(fallback.text, "ambiguous")
  end
)

test(
  "delivery.emit_reply_status emits replied, unverified, or cleared according to outcome",
  function()
    local events = {}
    local emitter = util.new_emitter()
    emitter.on(function(ev)
      table.insert(events, ev)
    end)

    comment_delivery.emit_reply_status(emitter, {
      thread_id = "th-1",
      delivery_id = "d-1",
      replied_ids = { "C-1" },
      unverified_ids = { "C-2" },
      cleared_ids = { "C-1", "C-2" },
    })
    assert_eq(#events, 2)
    assert_eq(events[1].type, "replied")
    assert_eq(events[1].unverified_ids, { "C-2" })
    assert_eq(events[2].type, "unverified")

    events = {}
    comment_delivery.emit_reply_status(emitter, {
      thread_id = "th-1",
      cleared_ids = { "C-3" },
    })
    assert_eq(#events, 1)
    assert_eq(events[1].type, "cleared")
    assert_eq(events[1].comment_ids, { "C-3" })
  end
)

test(
  "delivery batch registry tracks rekey, event buffering, rollback, and completion state",
  function()
    comment_delivery.reset()
    local batch = comment_delivery.create_batch("d-tmp", "th-1", {
      make_comment({ id = "C-1" }),
      make_comment({ id = "C-2" }),
      make_comment({ id = "C-3" }),
    })
    comment_delivery.rekey("d-tmp", "d-live")
    assert_eq(comment_delivery.get("d-tmp"), nil)
    assert_eq(comment_delivery.get("d-live"), batch)
    assert_eq(#comment_delivery.batches_for_thread("th-1"), 1)

    comment_delivery.buffer_event(batch, { kind = "turn_complete" })
    assert_eq(#comment_delivery.take_buffered_events(batch), 1)
    assert_eq(comment_delivery.take_buffered_events(batch), nil)

    comment_delivery.mark_item_rolled_back("th-1", comment_origin.comment_key(ORIGIN_A, "C-1"))
    assert_eq(batch.items[1].rolled_back, true)
    assert_eq(batch.state, "submitting")

    batch.items[2].archived = true
    comment_delivery.update_completion_state(batch)
    assert_eq(batch.state, "partial")

    batch.items[3].archived = true
    comment_delivery.update_completion_state(batch)
    assert_eq(batch.state, "completed")

    local full_rb = comment_delivery.create_batch("d-rb", "th-1", { make_comment({ id = "C-4" }) })
    comment_delivery.mark_item_rolled_back("th-1", comment_origin.comment_key(ORIGIN_A, "C-4"))
    assert_eq(full_rb.state, "rolled_back")
    comment_delivery.reset()
  end
)

-- state.lua pure is_sendable matrix

test(
  "state.is_sendable accepts non-empty user draft and rejects empty or agent-only draft",
  function()
    assert_eq(comment_state.is_sendable(make_comment()), true)
    assert_eq(
      comment_state.is_sendable(make_comment({ messages = { { role = "user", text = "   " } } })),
      false
    )
    assert_eq(
      comment_state.is_sendable(
        make_comment({ messages = { { role = "agent", text = "Finding" } } })
      ),
      false
    )
    assert_eq(comment_state.is_sendable(nil), false)
  end
)

test("state.is_sendable accepts sent comment only when draft_follow_up is non-empty", function()
  assert_eq(
    comment_state.is_sendable(make_comment({ persisted = "sent", draft_follow_up = nil })),
    false
  )
  assert_eq(
    comment_state.is_sendable(make_comment({ persisted = "sent", draft_follow_up = "  " })),
    false
  )
  assert_eq(
    comment_state.is_sendable(make_comment({ persisted = "sent", draft_follow_up = "Next step" })),
    true
  )
end)

test("state.is_sendable rejects resolved, dismissed, and origin_unverified comments", function()
  assert_eq(
    comment_state.is_sendable(
      make_comment({ persisted = "sent", confirmation = "resolved", draft_follow_up = "Saved" })
    ),
    false
  )
  assert_eq(comment_state.is_sendable(make_comment({ persisted = "dismissed" })), false)
  assert_eq(comment_state.is_sendable(make_comment({ origin_unverified = true })), false)
end)

-- relocate.lua

test(
  "relocate_comment shifts range via hunks and restores anchored when back at orig_range",
  function()
    local c = make_comment()
    local shifted = {
      "-- header 1",
      "-- header 2",
      "local a = 1",
      "local b = 2",
      "local c = 3",
      "return a + b + c",
    }
    local moved = comment_relocate.relocate_comment(c, shifted)
    assert_eq(moved.anchor, "moved")
    assert_eq(moved.range, { start_line = 4, end_line = 4 })
    assert_eq(moved.changed, true)

    local c_moved = make_comment({
      range = moved.range,
      anchor = moved.anchor,
      basis = moved.basis,
    })
    local restored = comment_relocate.relocate_comment(c_moved, {
      "local a = 1",
      "local b = 2",
      "local c = 3",
      "return a + b + c",
    })
    assert_eq(restored.anchor, "anchored")
    assert_eq(restored.range, { start_line = 2, end_line = 2 })
  end
)

test(
  "relocate_comment marks edited quote, missing file, and duplicated moved quote outdated",
  function()
    local c = make_comment()
    local edited = comment_relocate.relocate_comment(c, {
      "local a = 1",
      "local count = 2",
      "local c = 3",
      "return a + count + c",
    })
    assert_eq(edited.anchor, "outdated")
    assert_eq(edited.range, { start_line = 2, end_line = 2 })

    local missing = comment_relocate.relocate_comment(c, nil)
    assert_eq(missing.anchor, "outdated")

    local dup_moved = comment_relocate.relocate_comment(c, {
      "-- inserted",
      "local a = 1",
      "local b = 2",
      "local b = 2",
      "local c = 3",
      "return a + b + c",
    })
    assert_eq(dup_moved.anchor, "outdated")
  end
)

test(
  "relocate_comment keeps unchanged duplicate line anchored and validates fixed commit refs",
  function()
    local dup_lines = { "local b = 2", "local b = 2" }
    local c_dup = make_comment({
      range = { start_line = 2, end_line = 2 },
      orig_range = { start_line = 2, end_line = 2 },
      snapshot = {
        quote = "local b = 2",
        hash = vim.fn.sha256("local b = 2"),
        range = { start_line = 2, end_line = 2 },
      },
      basis = "local b = 2\nlocal b = 2\n",
    })
    assert_eq(comment_relocate.relocate_comment(c_dup, dup_lines).anchor, "anchored")

    local c_base = make_comment({ side = "base", base_ref = SHA_1 })
    assert_eq(comment_relocate.relocate_comment(c_base, nil).anchor, "anchored")
    assert_eq(
      comment_relocate.relocate_comment(c_base, nil, { base_unreadable = true }).anchor,
      "outdated"
    )
    local head_base = make_comment({ side = "base", base_ref = "HEAD" })
    assert_eq(comment_relocate.relocate_comment(head_base, nil).anchor, "outdated")
    assert_eq(
      comment_relocate.relocate_comment(
        make_comment({ target_ref = SHA_1 }),
        nil,
        { target_unreadable = true }
      ).anchor,
      "outdated"
    )
  end
)

-- store.lua

test(
  "store.normalize_remote and remote_dedupe_key canonicalize host and reject incomplete records",
  function()
    assert_eq(comment_store.normalize_remote({ repo = "org/demo", pr_number = 5 }), nil)
    assert_eq(comment_store.normalize_remote({ repo = "org/demo", comment_id = "1" }), nil)

    local norm = assert(comment_store.normalize_remote({
      host = "GitHub.COM",
      repo = "Org/Demo",
      pr_number = 5,
      comment_id = 42,
      body = "Check nil",
    }))
    assert_eq(norm.host, "github.com")
    assert_eq(norm.comment_id, "42")

    local k1 = comment_store.remote_dedupe_key(norm)
    local k2 = comment_store.remote_dedupe_key({
      repo = "org/demo",
      pr_number = 5,
      comment_id = "42",
    })
    assert_eq(k1, k2)
  end
)

test(
  "store.normalize_restored preserves v1 compatibility and flags unverified legacy closures",
  function()
    local ws = make_mem_ws()
    local same_ws = comment_store.normalize_restored(ws, {
      id = "C-1",
      file = "app.lua",
      base_ref = "HEAD",
      persisted = "sent",
      confirmation = "pending",
      target_thread_id = "t-1",
      review_closure = {
        execution_workspace_id = "ws-old",
        execution_workspace_root = "/repos/a",
        execution_file = "app.lua",
        execution_range = { start_line = 1, end_line = 1 },
        cross_workspace = false,
      },
    })
    assert_eq(same_ws.base_ref, nil)
    assert_eq(same_ws.source_origin.root, "/repos/a")
    assert_eq(same_ws.target_origin.root, "/repos/a")
    assert_eq(same_ws.review_closure.execution_origin.root, "/repos/a")

    local cross_legacy = comment_store.normalize_restored(ws, {
      id = "C-2",
      file = "app.lua",
      persisted = "sent",
      confirmation = "resolved",
      selected = true,
      review_closure = {
        execution_workspace_id = "ws-old-wt",
        execution_workspace_root = "/repos/other-wt",
        execution_file = "app.lua",
        execution_range = { start_line = 2, end_line = 2 },
        cross_workspace = true,
      },
    })
    assert_eq(cross_legacy.selected, false)
    assert_eq(cross_legacy.review_closure.execution_origin, nil)
    assert_eq(cross_legacy.review_closure.execution_origin_unverified, true)
  end
)

test(
  "store.normalize_restored and serialize preserve mismatched origin_unverified state",
  function()
    local ws = make_mem_ws()
    local restored = comment_store.normalize_restored(ws, {
      id = "C-1",
      file = "app.lua",
      source_origin = ORIGIN_B,
      persisted = "draft",
    })
    assert_eq(restored.origin_unverified, true)
    assert_eq(restored.source_origin.root, "/repos/b")

    local serialized = comment_store.serialize(restored)
    assert_eq(serialized.origin_unverified, true)
    assert_eq(serialized.source_origin.root, "/repos/b")
  end
)

test(
  "store.load_workspace validates missing, valid, unsupported version, and duplicate IDs",
  function()
    comment_store.reset()
    local ws_missing = make_mem_ws(function()
      return nil, nil, "missing"
    end)
    local empty_data, empty_err = comment_store.load_workspace(ws_missing)
    assert_eq(empty_err, nil)
    assert_eq(empty_data.next_seq, 1)
    assert_eq(comment_store.index_state(ws_missing), "empty")

    local ws_valid = make_mem_ws(function()
      return { version = 1, next_seq = 2, comments = { { id = "C-1" } } }, nil, "ok"
    end)
    local valid_data, valid_err = comment_store.load_workspace(ws_valid)
    assert_eq(valid_err, nil)
    assert_eq(valid_data.next_seq, 2)
    assert_eq(comment_store.index_state(ws_valid), "loaded")

    local ws_bad_ver = make_mem_ws(function()
      return { version = 99, next_seq = 1, comments = {} }, nil, "ok"
    end)
    local bad_v, bad_v_err = comment_store.load_workspace(ws_bad_ver)
    assert_eq(bad_v, nil)
    assert_contains(bad_v_err, "unsupported")
    assert_eq(comment_store.index_state(ws_bad_ver), "corrupt")

    local ws_dup = make_mem_ws(function()
      return {
        version = 1,
        next_seq = 3,
        comments = { { id = "C-1" }, { id = "C-1" } },
      },
        nil,
        "ok"
    end)
    local dup_res, dup_err = comment_store.load_workspace(ws_dup)
    assert_eq(dup_res, nil)
    assert_contains(dup_err, "duplicate")
    assert_eq(comment_store.index_state(ws_dup), "corrupt")
    comment_store.reset()
  end
)

suite.run()
