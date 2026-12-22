## Architecture

`lua/pide/` is an acyclic DAG enforced by `tests/smoke.lua` (`tests/arch_guard.lua`):

- **Layers (higher depends only on lower)**: `L0` (`config`, `lifecycle`, `process`, `transport_pi`, `util`) < `L1` (`workspace/` < `background/` < `subagents/` < `thread/`) < `L2` (`ui/` < `comments/`) < `L3` (`review/` ∥ `merge/`, no mutual dependency) < `L4` (`pr/` ∥ `plugin/pide.lua`, `init`, `keys`, `menus`, `health`; `L4` entry points call only `pide.pr`, and `pr/` cannot depend on `L4`).
- **Closed domains**: `workspace/`, `background/`, `subagents/`, `thread/`, `ui/`, `comments/`, `review/`, `merge/`, `pr/` expose public APIs only via `<domain>/init.lua`; submodules never `require` their own `<domain>/init.lua` and contain no intra-domain cycles.
- **Composition root**: `lua/pide/init.lua` registers lifecycle hooks and injects cross-domain callbacks.
- **Shared primitives**: L0 `util` hosts the emitter, disposables, cross-platform path and small UI-neutral helpers; L2 `ui` hosts `panel` (dock lifecycle, scratch buffers, buffer keymaps) and `list` (sparse-row navigation, index selection, range highlight) primitives consumed by `ui/`, `comments/`, `review/`, `merge/`, and `pr/`.

## Development & Verification

- `make test` — run `tests/smoke.lua` and `tests/test_*.lua` in headless Neovim against `tests/mock_pi.py` (does not substitute for manual real-terminal or live Pi model/OAuth verification).
- `make check` — run `luacheck` and `stylua --check` across `lua`, `plugin`, and `tests`.
- `make format` — format `lua`, `plugin`, and `tests` with `stylua`.

## Decision Boundaries

Proceed directly when requirements are clear and the change stays within these boundaries; otherwise, discuss with the author before implementing:

- **Scope**: no unrequested changes or features.
- **Complexity**: no complex mechanisms or non-obvious design trade-offs.
- **High-risk domains**: no unilateral decisions on **security, permissions, fault tolerance, or compatibility**—present options instead.

## Conventions

Keep code clean and concise.

### Comments

Do not add comments casually; write all comments in **English**. Aside from public module/function interface docs and Lua LSP annotations (`---@param`, `---@class`, …), add comments only for counter-intuitive behavior or deliberate trade-offs—never to restate code or explain idioms. Prefer extracting a named function or renaming over commenting.

### Tests

Prefer pure unit tests over integration tests: directly `require` the target submodule (or pure facade function) and test in-memory or scratch-buffer inputs without `with_workspace`, real `git`, or `mock_pi`. Reserve integration tests for real filesystem persistence, multi-process locks, real git worktree/commit operations, Pi RPC process lifecycles, and key cross-domain flows.

Keep every `test()` case single-responsibility: cover one behavior or one branch per `test()`. Update an existing `test()` only when changing the contract of that same behavior; add a separate `test()` for every new feature, branch, fallback, or error/rollback path—never bundle multiple sub-scenarios of a feature into one `test()`. Assert key outcomes with separate `assert()` statements rather than chaining independent checks with `and`.

Static test granularity rules (line limits, verification-assertion limits, and compound-`and` assertion checks) are enforced by `tests/suite_guard.lua` via `tests/smoke.lua`.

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
