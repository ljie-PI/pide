## General Guidelines

- Keep code clean and concise. Do not introduce unrequested changes or features; if an extra change seems warranted, confirm it with the author during planning first.
- During planning, proceed directly when requirements are unambiguous, but raise the bar for unilateral design decisions: always discuss before introducing complex mechanisms.
- Never decide unilaterally on **security, permissions, fault tolerance, or compatibility**—always discuss options with the author first, especially when the implementation is complex.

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

Do not add comments casually; always write them in **English**. Aside from public module/function interface docs and Lua LSP annotations (`---@param`, `---@class`, …), add comments **only** for counter-intuitive behavior or deliberate trade-off decisions—never to restate code or explain idioms. If a block needs a comment to be clear, extract a named function or rename instead.

### Tests

Do not add tests casually or chase coverage with redundant cases. When modifying existing behavior—especially when extending an existing branch or feature—update the existing test cases instead of adding new ones. Before adding any new test case, always check whether an existing test can be updated instead. Assert key outcomes only, rather than exhaustively checking every detail.

### Plans

Plan documents are working notes in `doc/plans/`, git-tracked; delete them when outdated. Once a plan is concrete enough to execute, turn it into tickets (issues), not more plan doc.

### Module Architecture

`lua/pide/` follows a strict 4-layer acyclic DAG across 6 closed domain directories, enforced with zero exemptions by `tests/smoke.lua` (`tests/arch_guard.lua`, Rules 1–3, 4a, and 4b):

- **L0 (`config`, `lifecycle`, `process`, `util`)**: zero upward dependencies; `config` stores defaults/live settings written only by `pide.setup()`, `lifecycle` provides ordered enable / reverse reset / error aggregation, `process` owns detached process-group teardown.
- **L1 (`workspace/`, `thread/`)**: `workspace/init.lua` (`pide.workspace`) encapsulates `.pide/` storage, single-writer locks, buffer guard, and cycle-free `source.lua` primitives; `thread/init.lua` (`pide.thread`) encapsulates Pi JSONL RPC transport, queue rollback, explicit fork, and `run_ephemeral`.
- **L2 (`ui/`, `comments/`)**: `ui/init.lua` (`pide.ui`) coordinates tabline, dual-buffer views, docks, floats, and thin `tab_session` with leaf `ui/actions.lua` (submodules never `require("pide.ui")`); `comments/init.lua` (`pide.comments`) owns `[C-<id>]` state (`comments/state.lua`), relocation, dispatch, and dock/float adapters.
- **L3 (`review/` ∥ `merge/`)**: parallel workflow domains with zero mutual dependency (`review/session.lua` privatizes diff sessions while `review/init.lua` preserves `not suspended` `diffopt` restore; `merge/synthesizer.lua` consumes `pide.thread.run_ephemeral`).
- **L4 (`plugin/pide.lua`, `init`, `keys`, `menus`, `health`)**: `init.lua` is the sole composition root registering lifecycle hooks and injecting typed UI/comment callbacks.
- **Testing seam & boundary**: Cross-domain code and tests call `<domain>/init.lua` only (white-box internal access is bounded to `tests/test_workspace.lua` and `tests/test_agent.lua` for low-level protocol & storage tests). Headless `make test` runs against `tests/mock_pi.py` and never substitutes for manual real-terminal or live Pi model/OAuth verification.
