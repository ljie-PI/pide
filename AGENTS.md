## Agent skills

### Issue tracker: GitHub

Issues and specs for this repo live as GitHub issues. Use the `gh` CLI for all operations.

#### Conventions

- **Create an issue**: `gh issue create --title "..." --body "..."`. Use a heredoc for multi-line bodies.
- **Read an issue**: `gh issue view <number> --json number,title,body,labels,comments`.
- **List issues**: `gh issue list --state open --json number,title,body,labels,comments --jq '[.[] | {number, title, body, labels: [.labels[].name], comments: [.comments[].body]}]'` with appropriate `--label` and `--state` filters.
- **Make an issue a sub-issue of a parent**: `gh issue create --parent <parent> ...`, or `gh issue edit <parent> --add-sub-issue <child>` afterwards (`gh` 2.94+). Older `gh`: `gh api --method POST repos/<owner>/<repo>/issues/<parent>/sub_issues -F sub_issue_id=<child-db-id>` (database id, as in **Blocking** below). Without sub-issues, put `Part of #<parent>` at the top of the child body.
- **Blocking**: GitHub's **native issue dependencies**, the canonical, UI-visible representation. Add an edge with `gh issue create --blocked-by <n>,<n> ...` or `gh issue edit <child> --add-blocked-by <blocker>` (`gh` 2.94+). Older `gh`: `gh api --method POST repos/<owner>/<repo>/issues/<child>/dependencies/blocked_by -F issue_id=<blocker-db-id>`, where `<blocker-db-id>` is the blocker's numeric **database id** (`gh api repos/<owner>/<repo>/issues/<n> --jq .id`, _not_ the `#number` or `node_id`). Where dependencies aren't available, fall back to a `Blocked by: #<n>, #<n>` line at the top of the child body. A ticket is unblocked when every blocker is closed.
- **Count open blockers**: `gh api repos/<owner>/<repo>/issues/<n> --jq .issue_dependencies_summary.blocked_by` (open blockers only; 0 means startable). `gh issue view <n> --json blockedBy` also lists closed blockers, so filter it: `--jq '[.blockedBy.nodes[] | select(.state == "OPEN")] | length'`.
- **Comment on an issue**: `gh issue comment <number> --body "..."`
- **Apply / remove labels**: `gh issue edit <number> --add-label "..."` / `--remove-label "..."`
- **Close**: post the explanation with `gh issue comment <number> --body "..."`, then `gh issue close <number>`. On an already-closed issue, `gh issue close --comment` drops the comment and still exits 0.

Infer the repo from `git remote -v`; `gh` does this automatically when run inside a clone.

File issues only into the user's own repo. Never file into `mattpocock/skills` (the repo these skills come from) unless the user owns it. In a fork, `gh` can default to the upstream parent, so before the first `gh issue create` of a session, check the target with `gh repo view --json nameWithOwner` and confirm it with the user if it is not their repo.

#### Pull requests as a triage surface

**PRs as a request surface: no.** _(Set to `yes` if this repo treats external PRs as feature requests; `/triage` reads this flag.)_

When set to `yes`, PRs run through the same labels and states as issues, using the `gh pr` equivalents:

- **Read a PR**: `gh pr view <number>`, then `gh pr view <number> --comments` (off a TTY, `--comments` prints only the comments, not the body), and `gh pr diff <number>` for the diff.
- **List external PRs for triage**: `gh api --paginate 'repos/{owner}/{repo}/pulls?state=open' --jq '.[] | select(.author_association | IN("OWNER","MEMBER","COLLABORATOR") | not) | {number, title, author: .user.login, author_association, labels: [.labels[].name]}'`.
- **Comment / label / close**: `gh pr comment`, `gh pr edit --add-label`/`--remove-label`, `gh pr close`.

GitHub shares one number space across issues and PRs, so a bare `#42` may be either: resolve with `gh pr view 42` and fall back to `gh issue view 42`.

#### When a skill says "publish to the issue tracker"

Create a GitHub issue.

#### When a skill says "fetch the relevant ticket"

Read it as in **Read an issue** above.

#### Wayfinding operations

Used by `/wayfinder`. The **map** is a single issue with **child** issues as tickets.

- **Map**: a single issue labelled `wayfinder:map`, holding the Notes / Decisions-so-far / Fog body. `gh issue create --label wayfinder:map`.
- **Child ticket**: an issue linked to the map as a GitHub sub-issue (see **Make an issue a sub-issue of a parent**). Where sub-issues aren't enabled, add the child to a task list in the map body and put `Part of #<map>` at the top of the child body. Labels: `wayfinder:<type>` (`research`/`prototype`/`grilling`/`task`). Once claimed, the ticket is assigned to the driving dev.
- **Blocking**: see **Blocking** under Conventions.
- **Frontier query**: list the map's open children (`gh issue list --state open`, scoped to the map's sub-issues / task list), drop any with an open blocker (see **Count open blockers**, or an open issue in the `Blocked by` line) or an assignee; first in map order wins.
- **Claim**: `gh issue edit <n> --add-assignee @me`, the session's first write.
- **Resolve**: `gh issue comment <n> --body "<answer>"`, then `gh issue close <n>`, then append a context pointer (gist + link) to the map's Decisions-so-far.

### Domain docs

Single-context. Domain documentation lives in this file, in the `## Glossary` and `## Architecture decisions` sections below. Create these sections lazily — only when terms or decisions actually get resolved (typically via `/domain-modeling`). Don't create empty placeholders upfront.

When your output names a domain concept (in an issue title, a refactor proposal, a hypothesis, a test name), use the term as defined in the glossary. Don't drift to synonyms the glossary explicitly avoids. If the concept you need isn't there, that's a signal: either you're inventing language the project doesn't use (reconsider) or there's a real gap (note it for `/domain-modeling`).

If your output contradicts an existing ADR, surface it explicitly rather than silently overriding:

> _Contradicts ADR-0007 (event-sourced orders), but worth reopening because…_

## Conventions

### Comments

Comment sparingly. Comments explain *why*, not *what*. Write all comments in **English**.

**When to comment:**

- **Non-obvious trade-offs or caveats**: when the code does something surprising, or a simpler-looking approach was rejected for a reason, say why.
- **Lua LSP annotations**: `---@param`, `---@return`, `---@type`, `---@class`, etc., where lua-language-server needs them for types and autocomplete.
- **Public API docstrings**: a one-line contract (param/return meaning) on exported functions and modules, written in LSP annotation style.

**When not to comment:**

- To restate what the code does (`-- increment i`).
- To explain the language or a well-known idiom.
- Where the code is already clear from good names and structure.

If you're tempted to add a comment to explain what a block does, prefer extracting a named function or renaming instead.

### Plans

Plan documents are working notes in `doc/plans/`, tracked in git. Delete plans that are outdated or no longer needed.

Once a plan is concrete enough to execute, turn it into **tickets** (GitHub issues — see Issue tracker above) instead of keeping it as a plan doc.

**Not plans:** ADRs (see Architecture decisions below) record *decisions* that are committed and persistent — don't put those in `doc/plans/`. Specs and issues live in the issue tracker, not here.

## Glossary

_(No entries yet. Add domain terms here as they get resolved via `/domain-modeling`.)_

## Architecture decisions

### ADR-0001: Pi transport is JSONL RPC over `vim.system`, reconciled via `get_entries`

**Status**: Accepted — verified against `pi` 1.4.0 on 2026-12-02 (issue #15).

**Context**: M1 replaces the termopen transport. The plan assumed a structured protocol with native interrupt/fork APIs and event-level dedup ids. Measurement showed ten assumptions wrong, three of them structural.

**Decision**:

- Spawn `pi --mode rpc --session-dir <workspace>/.pide/sessions` via `vim.system()` (detached process group, JSONL on stdio). `backend_session_id` materializes at spawn (`get_state`); stop = close stdin (`write(nil)`), which aborts a running turn.
- Transcript source of truth is `get_entries` — not `get_messages` (compacted projection) and not `.jsonl` (lazily flushed; `bashExecution` entries never hit disk). Dedup key: `(session_file, entry_id)`; fork/clone copy entry ids verbatim, so ids are not globally unique.
- No native `interrupt` — implement as `abort` + re-prompt. `compact` aborts the current run and does not drain the queue: always `clear_queue` and re-queue drafts before compacting. Steer/follow-up in idle state only queue (never execute): disable them when idle.
- Reconnect: full `get_entries`, then incremental via `since:leafId`; a missing since-id (`Entry not found`) triggers full repull. A user turn with no assistant reply after an interrupted run is `interrupted`, never auto-resend.
- Fork response carries no new session id → call `get_state` immediately after. Lineage: Pi only records `parentSession` (file path); `parent_id` / `fork_entry_id` are maintained by pide. Source session files are immutable (sha256-verified).
- Single-writer is enforced by pide: Pi has no session lock (two processes can open one session, mutually invisible).

**Consequences**: contract is version-locked to `pi` 1.4.0 — re-verify these behaviors against the upgraded version before relying on them (see issue #15 findings). Unverified and deferred: extension-UI subprotocol, stdout backpressure (→ #18/#25), `threshold|overflow` compaction, `auto_retry_*` events.

### ADR-0002: In-process host lifecycle with `.pide/` single-writer lock

**Status**: Accepted — verified on nvim 0.12.6 / macOS / APFS on 2026-12-02 (issue #13).

**Context**: The host lives in-process (Lua, no daemon). Five host events × four thread states had to be pinned before M1 could be written; five assumptions (e.g. `SystemObj:pkill`) turned out wrong.

**Decision**:

- Lockfile records pid, pgid, start time, host, nonce. Second instance on the same workspace degrades read-only with a visible warning — never silently overwrites. Stale-lock recovery: `uv.kill(pid, 0)` plus `ps -o stat=` (zombies probe as alive), cross-checked with pgid and start time.
- Child processes: `detach = true` (own process group). Stop order is group-SIGTERM → SIGKILL escalation → `wait()`; `wait()` alone hangs on grandchild-inherited pipes (0.12.6 has no `SystemObj:pkill`).
- `VimLeavePre` handler is fully `pcall`-wrapped: one throwing handler silently cancels every later handler and `VimLeave`.
- Persistence: `.pide/` = `threads.json`, `comments.json`, `lock`, `artifacts/`, `plans/`, `sessions/`. Writes are tmp+rename atomic; structural changes fsync, streaming is debounced (APFS fsync ≈ 10 ms/write vs 0.45 ms). `.pide/` stays out of `git status` via `info/exclude` (works in main repo and worktrees).
- Crash recovery at startup: sweep `.tmp` leftovers, reclaim stale lock, verify pid/pgid/start then group-kill orphans, mark running → interrupted, keep queues. Hiding windows / reloading UI never kills handles (verified: streaming continues with no window).

**Consequences**: SIGKILL and `os.exit` get no cleanup by design — startup reconciliation is the recovery path. Windows and network filesystems are out of scope (ADR-0005).

### ADR-0003: Two-stage comment relocation with an explicit `basis`

**Status**: Accepted — verified on nvim 0.12.6 on 2026-12-02 (issue #12, 178 checks).

**Context**: PRD §6.5 identity is id + snapshot (quote/hash/range). The naive "diff hunks + hash" scheme mis-anchors on duplicated code and diverges after the first move.

**Decision**:

- Identity: `id` + `snapshot` (quote, hash, creation range) are immutable; only `range`, `anchor`, `basis` are ever updated. Dirty buffer lines take precedence over disk content.
- Stage 1: `vim.text.diff(…, { result_type = "indices" })` hunk mapping of the **current** range against its **`basis`** (the content version the range belongs to), with exact hash verification at the mapped position. `basis` is a required persisted field (issue #20's schema); `snapshot.range` diverges after the first move and cannot back stage 1.
- Stage 2 (fallback): global unique-text match on quote; `match_count == 1` → relocate as `moved`; 0 or ≥ 2 → `outdated`, snapshot preserved.
- Duplicate-quote guard: a **moved** range whose quote is not unique → `outdated` (xdiff aligns duplicate blocks and the hash check passes — measured). Unchanged file → stays `anchored` even on duplicated lines: PRD §6.5 "unchanged stays anchored" outranks the ticket's literal "always outdated"; this ADR settles that wording.
- Diff base: `base_ref` must be a resolved commit SHA, never `"HEAD"` (drifts on commit). Relocation is recomputed before every send; `outdated` comments stay sendable (snapshot + flag).
- Not usable: `linematch` (no effect on `indices` output) and negative `on_hunk` returns (raise `diff operation failed`).

**Consequences**: #20 gains the `basis` field; #22 implements exactly this contract. Measured only on macOS/nvim 0.12.6 (ADR-0005).

### ADR-0004: Send-key contract without runtime terminal detection

**Status**: Accepted — verified on nvim 0.12.6 / Ghostty / tmux 3.8 on 2026-12-02 (issue #14).

**Context**: Ctrl+Enter reporting depends on the *terminal's* keyboard protocol, not on Neovim, and runtime detection is not exposed (`v:termresponse` is empty). A naive design would silently break per terminal.

**Decision**:

- No runtime detection. Always bind all three: default send key `<C-CR>` (kitty CSI-u and modifyOtherKeys both decode to `<C-CR>`; real Ghostty measured reporting it), unconditional fallback `<C-x><CR>`, and the `:PideSend[!] [--steer|--interrupt] [text]` Ex command.
- Insert-mode `<CR>` stays a native newline and is never remapped to send.
- Banned keys, asserted in tests: `<D-…>` (macOS terminals never deliver Cmd) and `<C-s>` (XOFF flow control).
- Winbar hint text is a pure function of the resolved config; it never claims Ctrl+Enter when the terminal's capability is unknown.
- Measured traps: `ESC[13:5u` decodes as plain `<CR>` (a silent newline — never rely on colon variants); `ESC[57414;5u` reaches `<C-kEnter>` in the mapping layer while `getcharstr` reads `<C-CR>`; `vim.on_key` reports `K_IGNORE` once a mapping eats the key, so decode and mapping-hit verdicts must be measured in separate sessions; headless `keytrans` does not decode CSI-u at all.

**Consequences**: M2 (#19) implements one keys resolver (`send_key`, `composer_send_fallback`, `:PideSend`), no platform branches; config parsing is regressible headless, terminal-layer behavior must be re-measured per environment.

### ADR-0005: Phase-1 platform support matrix

**Status**: Accepted — scope declaration from M0 (issues #12–#15).

**Context**: The PRD never declared target platforms. Neovim's API surface is portable, but the seams this plugin lives on (terminal keyboard protocols, POSIX process semantics, filesystem atomicity, the `pi` binary) are not covered by Neovim's guarantees — portability there is earned per platform by measurement, not assumed.

**Decision**:

- **Tier 1, verified**: macOS, local filesystem (APFS), nvim 0.12.6, kitty-protocol terminals (Ghostty measured: reports `<C-CR>`), tmux 3.8 (modifyOtherKeys branch).
- **Tier 2, expected but unverified**: Linux + local FS — same POSIX signal/lock/atomic-write semantics assumed. Verify before claiming support; promotion updates this ADR.
- **Explicitly unsupported in phase 1**: Windows (no POSIX signals; needs `taskkill /T` and a different lock design — a new ADR if ever attempted) and network filesystems (NFS/SMB) for `.pide/` and Pi sessions (lock and tmp+rename semantics do not hold → degrade read-only on detection, never write).
- Version locks: nvim ≥ 0.12 and `pi` 1.4.0; re-verify the affected contracts (issues #12–#15 findings) after either upgrade.

**Consequences**: CI (ubuntu) covers `make test` only; platform verification is a per-environment, on-upgrade activity, not a CI artifact. Terminal coverage beyond Ghostty/tmux relies on the always-bound fallback + `:PideSend` (ADR-0004) rather than per-terminal detection.

