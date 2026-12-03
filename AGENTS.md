## Issue tracker: GitHub

Issues and specs for this repo live as GitHub issues. Use the `gh` CLI for all operations; the repo is inferred from `git remote -v`.

- **Create / read / list**: `gh issue create --title "…" --body "…"` (heredoc for multi-line) · `gh issue view <n> --json number,title,body,labels,comments` · `gh issue list --state open --json …` with `--label` / `--state` filters.
- **Sub-issues**: `gh issue create --parent <p> …` or `gh issue edit <p> --add-sub-issue <c>` (gh 2.94+; older gh needs the REST endpoint with the child's database id). Without sub-issues: `Part of #<parent>` at the top of the child body.
- **Blocking** (native issue dependencies, the canonical representation): `gh issue create --blocked-by <n>,…` or `gh issue edit <child> --add-blocked-by <blocker>`; fallback: a `Blocked by: #<n>` line atop the child body. A ticket is unblocked when every blocker is closed. Count open blockers: `gh api repos/<owner>/<repo>/issues/<n> --jq .issue_dependencies_summary.blocked_by` (0 = startable).
- **Comment / labels / close**: `gh issue comment <n> --body "…"` · `gh issue edit <n> --add-label/--remove-label "…"` · close = post the explanation comment first, then `gh issue close <n>`.
- A bare `#42` may be an issue or a PR (shared number space): resolve with `gh pr view 42`, fall back to `gh issue view 42`.
- Skill language mapping: "publish to the issue tracker" = create an issue; "fetch the relevant ticket" = read an issue as above.
- PRs as a request surface: **no** (`/triage` reads this flag).
- Wayfinding (`/wayfinder`): the map is one issue labelled `wayfinder:map`; child tickets are its sub-issues (labels `wayfinder:<type>`, `Part of #<map>` fallback; drop tickets with open blockers or an assignee, first in map order wins). Claim: `gh issue edit <n> --add-assignee @me`. Resolve: comment the answer, close, then append a context pointer to the map's Decisions-so-far.
- File issues only into the user's own repo; in a fork, confirm the target (`gh repo view --json nameWithOwner`) before the first `gh issue create` of a session.

## Conventions

### Comments

Comment sparingly; explain *why*, never *what*; always in **English**. Comment for: non-obvious trade-offs or caveats, Lua LSP annotations (`---@param`, `---@class`, …), one-line contract docstrings on public modules. Never to restate code or explain idioms. If a block needs a comment to be clear, extract a named function or rename instead.

### Plans

Plan documents are working notes in `doc/plans/`, git-tracked; delete them when outdated. Once a plan is concrete enough to execute, turn it into tickets (issues), not more plan doc. ADRs are persistent decisions — they live in this file, never in `doc/plans/`.

### Domain docs

Glossary and ADRs live in this file, created lazily when terms or decisions are actually resolved (typically via `/domain-modeling`) — no empty placeholders upfront. Name domain concepts exactly as the glossary defines them; if a term is missing, reconsider the language or note the gap. Output contradicting an ADR must surface it explicitly (e.g. "> _Contradicts ADR-0007 (…), worth reopening because…_"), never override silently.

### Module Architecture

`lua/pide/` follows a strict 4-layer acyclic DAG across 6 closed domain directories, enforced with zero exemptions by `tests/smoke.lua` (`tests/arch_guard.lua`, Rules 1–3, 4a, and 4b):

- **L0 (`config`, `lifecycle`, `process`, `util`)**: zero upward dependencies; `config` stores defaults/live settings written only by `pide.setup()`, `lifecycle` provides ordered enable / reverse reset / error aggregation, `process` owns detached process-group teardown (ADR-0002).
- **L1 (`workspace/`, `thread/`)**: `workspace/init.lua` (`pide.workspace`) encapsulates `.pide/` storage, single-writer locks, buffer guard, and cycle-free `source.lua` primitives; `thread/init.lua` (`pide.thread`) encapsulates Pi JSONL RPC transport, queue rollback, explicit fork, and `run_ephemeral`.
- **L2 (`ui/`, `comments/`)**: `ui/init.lua` (`pide.ui`) coordinates tabline, dual-buffer views, docks, floats, and thin `tab_session` with leaf `ui/actions.lua` (submodules never `require("pide.ui")`); `comments/init.lua` (`pide.comments`) owns `[C-<id>]` state (`comments/state.lua`), relocation, dispatch, and dock/float adapters.
- **L3 (`review/` ∥ `merge/`)**: parallel workflow domains with zero mutual dependency (`review/session.lua` privatizes diff sessions while `review/init.lua` preserves `not suspended` `diffopt` restore; `merge/synthesizer.lua` consumes `pide.thread.run_ephemeral`).
- **L4 (`plugin/pide.lua`, `init`, `keys`, `menus`, `health`)**: `init.lua` is the sole composition root registering lifecycle hooks and injecting typed UI/comment callbacks.
- **Testing seam & boundary**: Cross-domain code and tests call `<domain>/init.lua` only (white-box internal access is bounded to `tests/test_workspace.lua` and `tests/test_agent.lua` for ADR-0001/0002/0005 verification). Headless `make test` runs against `tests/mock_pi.py` and never substitutes for manual real-terminal (ADR-0004) or live Pi model/OAuth verification (ADR-0005).

## Glossary

_(No entries yet. Add domain terms here as they get resolved via `/domain-modeling`.)_

## Architecture decisions

Numbered `ADR-NNNN: title` with Status / Context / Decision / Consequences. Measured against nvim 0.12.6, `pi` 1.4.0, macOS on 2026-12-02 — re-verify the affected ADRs on version bumps (ADR-0005).

| ADR | Decision (one line) | Locked to |
| --- | --- | --- |
| 0001 | Pi transport: JSONL RPC via `vim.system`; `get_entries` is the only transcript source of truth | `pi` 1.4.0 |
| 0002 | In-process host lifecycle, `.pide/` single-writer lock, group-kill-then-`wait` | nvim 0.12.6 |
| 0003 | Two-stage comment relocation with a required `basis` field | nvim 0.12.6 |
| 0004 | Send keys: no runtime detection; always bind default + fallback + `:PideSend` | nvim 0.12.6 |
| 0005 | Platform support matrix and version locks | nvim 0.12 / `pi` 1.4.0 |

### ADR-0001: Pi transport is JSONL RPC over `vim.system`, reconciled via `get_entries`

**Status**: Accepted — measured against `pi` 1.4.0, 2026-12-02 (#15).

**Context**: M1 replaces the termopen transport; ten plan assumptions failed measurement, three structurally.

**Decision**:

- Spawn `pi --mode rpc --session-dir <ws>/.pide/sessions` via `vim.system()` (detached process group, JSONL stdio). `backend_session_id` materializes at spawn; stop = close stdin (`write(nil)`), which aborts a running turn.
- Transcript source of truth: `get_entries` — `get_messages` is a compacted projection, `.jsonl` is lazily flushed (`bashExecution` never hits disk). Dedup key `(session_file, entry_id)`; fork/clone copy entry ids → ids are not globally unique.
- No native `interrupt` → `abort` + re-prompt. `compact` aborts the run and does not drain the queue → `clear_queue` + re-queue drafts first. Idle `steer`/`follow_up` only queue (never execute) → disable when idle.
- Reconnect: full `get_entries`, then `since:leafId`; unknown `since` → full repull. A user turn with no assistant reply is `interrupted`, never auto-resend.
- Fork response carries no new session id → `get_state` right after. Pi lineage is only `parentSession`; `parent_id`/`fork_entry_id` are maintained by pide; source session files are immutable.
- Pi has no session lock → single-writer is enforced by pide (ADR-0002's lock).

**Consequences**: re-verify against a new `pi` before relying on this; deferred unverified: extension-UI subprotocol, stdout backpressure (→ #18/#25), `threshold|overflow` compaction, `auto_retry_*` events.

### ADR-0002: In-process host lifecycle with `.pide/` single-writer lock

**Status**: Accepted — measured on nvim 0.12.6 / macOS / APFS, 2026-12-02 (#13).

**Context**: No daemon; five host events × four thread states pinned before M1; five assumptions (e.g. `SystemObj:pkill`) failed.

**Decision**:

- Lockfile = pid, pgid, start time, host, nonce. Second instance → read-only + visible warning, never silent overwrite. Stale-lock recovery: `uv.kill(pid, 0)` + `ps -o stat=` (zombies probe as alive), cross-checked with pgid and start time.
- Children: `detach = true` (own process group); stop = group SIGTERM → SIGKILL escalation → `wait()` last (`wait()` alone hangs on inherited pipes; 0.12.6 has no `SystemObj:pkill`).
- `VimLeavePre`: reliable for `:qa!` / `:cquit` / SIGTERM / SIGINT / SIGHUP / tmux-close; wrap the whole handler in `pcall` — one throw cancels every later handler and `VimLeave`.
- `.pide/` = `threads.json`, `comments.json`, `lock`, `artifacts/`, `plans/`, `sessions/`; tmp+rename atomic; fsync structural changes only, debounce streaming (APFS fsync ≈ 10 ms/write); hidden from `git status` via `info/exclude` (works in worktrees).
- SIGKILL / `os.exit` get no cleanup by design → startup reconciliation: sweep `.tmp`, reclaim stale lock, verify then group-kill orphans, mark running → interrupted, keep queues.
- Hiding windows / reloading UI never kills handles (streaming continues with no window).

**Consequences**: Windows and network filesystems are out of scope (ADR-0005).

### ADR-0003: Two-stage comment relocation with an explicit `basis`

**Status**: Accepted — measured on nvim 0.12.6, 2026-12-02 (#12, 178 checks).

**Context**: PRD §6.5 identity = id + snapshot; naive "hunks + hash" mis-anchors on duplicates and diverges after the first move.

**Decision**:

- Identity immutable: `id` + `snapshot` (quote/hash/range); only `range`, `anchor`, `basis` are updated. Dirty buffer lines beat disk content.
- Stage 1: `vim.text.diff(…, { result_type = "indices" })` maps the **current** range against its **`basis`** (the content version the range belongs to) + exact hash verify. `basis` is a required persisted field (#20 schema) — `snapshot.range` diverges after the first move.
- Stage 2: unique-quote match; exactly 1 hit → `moved`; 0 or ≥ 2 → `outdated` (snapshot kept).
- Guards: moved + non-unique quote → `outdated` (xdiff aligns duplicate blocks and passes the hash check); unchanged file stays `anchored` even on duplicated lines (PRD §6.5 outranks the ticket's literal "always outdated" — settled here); `base_ref` = resolved commit SHA, never `"HEAD"`.
- Recompute before every send; `outdated` stays sendable (snapshot + flag). `linematch` and negative `on_hunk` returns are not usable.

**Consequences**: #20 gains the `basis` field; #22 implements exactly this contract.

### ADR-0004: Send-key contract without runtime terminal detection

**Status**: Accepted — measured on nvim 0.12.6 / Ghostty / tmux 3.8, 2026-12-02 (#14).

**Context**: Ctrl+Enter reporting is the *terminal's* protocol, not Neovim's; runtime detection is not exposed (`v:termresponse` is empty).

**Decision**:

- Always bind all three, no detection: default `<C-CR>` + unconditional fallback `<C-x><CR>` + `:PideSend[!] [--steer|--interrupt] [text]`.
- Insert-mode `<CR>` stays a native newline. Banned keys (assert in tests): `<D-…>` (macOS terminals never deliver Cmd), `<C-s>` (XOFF flow control).
- Winbar hint = pure function of the resolved config; never claims Ctrl+Enter when the terminal's capability is unknown.
- Measured traps: `ESC[13:5u` decodes as plain `<CR>` (a silent newline); `ESC[57414;5u` hits `<C-kEnter>` in mappings while `getcharstr` reads `<C-CR>`; `vim.on_key` reports `K_IGNORE` once a mapping eats the key (decode vs mapping-hit verdicts: separate sessions); headless `keytrans` never decodes CSI-u.

**Consequences**: #19 implements one keys resolver (`send_key`, `composer_send_fallback`, `:PideSend`), no platform branches.

### ADR-0005: Phase-1 platform support matrix

**Status**: Accepted — scope declaration from M0, 2026-12-02 (#12–#15).

**Context**: The PRD never declared platforms. Neovim's API is portable, but the seams this plugin lives on (terminal protocols, POSIX process semantics, FS atomicity, `pi`) are not covered by Neovim's guarantees — portability is earned per platform by measurement.

**Decision**:

- **Verified (Tier 1)**: macOS / APFS, nvim 0.12.6, kitty-protocol terminals (Ghostty measured: reports `<C-CR>`), tmux 3.8 (modifyOtherKeys branch).
- **Expected, unverified (Tier 2)**: Linux + local FS; verify before claiming support; promotion updates this ADR.
- **Unsupported in phase 1**: Windows (no POSIX signals; would need `taskkill /T` + a different lock design — a new ADR if attempted); network filesystems for `.pide/` and Pi sessions → degrade read-only on detection, never write.
- Version locks: nvim ≥ 0.12 and `pi` 1.4.0; re-verify affected ADRs (issues #12–#15 findings) after either upgrade.

**Consequences**: CI (ubuntu) covers `make test` only; platform verification is per-environment, on-upgrade work, not a CI artifact. Terminals beyond Ghostty/tmux rely on the always-bound fallback + `:PideSend` (ADR-0004).
