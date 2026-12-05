## General Guidelines

- Keep code clean and concise. Do not introduce unrequested changes or features; confirm any extra change with the author during planning first.
- Proceed directly when requirements are unambiguous, but discuss with the author before introducing complex mechanisms or non-obvious design trade-offs.
- Never make unilateral decisions on **security, permissions, fault tolerance, or compatibility**—always discuss options with the author first.

## Development & Verification

- `make test` — run `tests/smoke.lua` and `tests/test_*.lua` in headless Neovim against `tests/mock_pi.py` (does not substitute for manual real-terminal or live Pi model/OAuth verification).
- `make check` — run `luacheck` and `stylua --check` across `lua`, `plugin`, and `tests`.
- `make format` — format `lua`, `plugin`, and `tests` with `stylua`.

## Architecture

`lua/pide/` is an acyclic DAG across layers L0–L4 and 6 closed domains (`workspace/`, `thread/`, `ui/`, `comments/`, `review/`, `merge/`), enforced by `tests/smoke.lua` (`tests/arch_guard.lua`):

- **L0 (`config`, `lifecycle`, `process`, `util`)**: zero upward dependencies. `config` stores defaults and live settings written only by `pide.setup()`; `lifecycle` provides ordered enable, reverse reset, and error aggregation; `process` handles detached process-group teardown.
- **L1 (`workspace/`, `thread/`)**: `pide.workspace` owns `.pide/` storage, single-writer locks, buffer guard, and workspace sources; `pide.thread` owns Pi JSONL RPC transport, queue rollback, fork, transcripts, and `run_ephemeral` (`thread/` may depend on `workspace/`).
- **L2 (`ui/`, `comments/`)**: `pide.ui` owns tabline, dual-buffer views, docks, floats, and tab sessions; `pide.comments` owns `[C-<id>]` state, anchoring/relocation, dispatch, and comment dock/float views (`comments/` may depend on `ui/`).
- **L3 (`review/` ∥ `merge/`)**: parallel workflow domains with no mutual dependency. `pide.review` owns diff review sessions; `pide.merge` owns thread handoff synthesis via `pide.thread.run_ephemeral`.
- **L4 (`plugin/pide.lua`, `init`, `keys`, `menus`, `health`)**: `init.lua` is the sole composition root, registering lifecycle hooks and injecting cross-domain callbacks.
- **Domain boundary**: cross-domain imports call `<domain>/init.lua` only; domain submodules never `require` their own `<domain>/init.lua` and contain no intra-domain cycles.

## Conventions

### Comments

Do not add comments casually; write all comments in **English**. Aside from public module/function interface docs and Lua LSP annotations (`---@param`, `---@class`, …), add comments only for counter-intuitive behavior or deliberate trade-offs—never to restate code or explain idioms. Prefer extracting a named function or renaming over commenting.

### Tests

Do not add tests casually or chase coverage with redundant cases. When modifying existing behavior—especially when extending an existing branch or feature—update existing test cases rather than adding new ones; always check whether an existing test can be updated before adding a new case. Assert key outcomes only. Tests call `<domain>/init.lua` only, except the white-box allowlist (`tests/test_workspace.lua`, `tests/test_agent.lua`) for low-level storage and protocol internals.

### Documentation

Keep documentation concise. When changing code, search for and update all affected docs in the same change.

- **Project docs** (e.g., `AGENTS.md`): objectively state how the project is implemented, with no extra commentary or explanation.
- **User docs** (e.g., `README.md`, `doc/pide.txt`): state only how to use the feature—do not explain why to use it or reference internal implementation details.
- **No session context**: write every doc edit as a self-contained description of the current state; never explain, justify, or narrate changes using the current agent session context.

## Workflow: Plans & Issues

### Plans

Working notes live in `doc/plans/` (git-tracked) and are deleted once outdated. Once a plan is concrete enough to execute, turn it into GitHub issues rather than expanding the plan doc.

### Issue Tracker (GitHub)

Issues and specs live as GitHub issues, managed via the `gh` CLI (repo inferred from `git remote -v`).

- **Create / read / list**: `gh issue create --title "…" --body "…"` (heredoc for multi-line) · `gh issue view <n> --json number,title,body,labels,comments` · `gh issue list --state open --json …` (`--label` / `--state`).
- **Sub-issues**: `gh issue create --parent <p> …` or `gh issue edit <p> --add-sub-issue <c>` (`gh` 2.94+; older versions require the REST endpoint with the child database id). Fallback: `Part of #<parent>` at the top of the child body.
- **Blocking**: native issue dependencies are canonical—`gh issue create --blocked-by <n>,…` or `gh issue edit <child> --add-blocked-by <blocker>` (fallback: `Blocked by: #<n>` at the top of the child body). Unblocked when every blocker is closed; count open blockers via `gh api repos/<owner>/<repo>/issues/<n> --jq .issue_dependencies_summary.blocked_by` (`0` = startable).
- **Comment / labels / close**: `gh issue comment <n> --body "…"` · `gh issue edit <n> --add-label/--remove-label "…"` · close by posting an explanation comment first, then `gh issue close <n>`.
- **Shared `#<n>` references**: resolve bare `#42` with `gh pr view 42`, falling back to `gh issue view 42`.
- **Target repo**: file issues only in the user's own repo; in a fork, confirm the target (`gh repo view --json nameWithOwner`) before the first `gh issue create` of a session.
- **Skill language mapping**: "publish to the issue tracker" = create an issue; "fetch the relevant ticket" = read an issue.
- **PRs as a request surface**: **no** (`/triage` reads this flag).
- **Wayfinding (`/wayfinder`)**: map = one issue labelled `wayfinder:map`; child tickets = its sub-issues (labels `wayfinder:<type>`, `Part of #<map>` fallback; skip tickets with open blockers or an assignee, first in map order wins). Claim: `gh issue edit <n> --add-assignee @me`. Resolve: comment the answer, close, then append a context pointer to the map's Decisions-so-far.
