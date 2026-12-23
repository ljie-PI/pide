<p align="center">
  <picture>
    <source srcset="assets/pide.svg">
    <img src="assets/pide.png" width="128" alt="pide.nvim">
  </picture>
</p>

# pide.nvim

A native agentic IDE inside Neovim 0.12+, powered by `pi --mode rpc`.

`pide.nvim` brings multi-thread AI coding workflows into Neovim's native editing model without overriding core Vim motions, operators, or unsaved buffers.

## Features

- **Workspaces**: Open a Git repository in place, attach an existing worktree, or create isolated worktree Workspaces—each in its own Tabpage (`gt` / `gT`) with Park/Reactivate and Archive/Restore.
- **Multi-Thread Chat & Queue**: Read-only Markdown transcript stacked above an editable composer alongside your code buffers, with image attachments, context references (files, buffers, diagnostics, Git diff), model/thinking switching, inline Extension UI prompts, and a bottom Queue/Background shelf.
- **Anchored Comments**: Attach multi-turn `[C-<id>]` comments to files, diff hunks, or plan docs, review and batch-send Follow-up/Steer or dispatch to subagents from the Comment Dock, and track replies, resolution, and shifted lines as code changes.
- **Diff Review & AI Reviewer**: Side-by-side or single-column diff review (`:PideReview`, `:PideReviewScope`) across uncommitted changes, branches, commits, merge-bases, or ref ranges, plus Standards + Spec AI Reviewer runs (`:PideReviewRun`) that land findings as comments with rework and incremental re-review.
- **Plans, Subagents & Background Tasks**: Edit and dispatch step-by-step plans (`:PidePlan`, `:PidePlanReview`) with optional per-step auto-commit, run parallel subagents (`:PideSubagent`), and inspect or stop background commands (`:PideBackground`).
- **Fork, Merge & Worktree Handoff**: Fork a Thread from its current or any historical node in the Thread Tree (`<leader>at`), merge multiple Threads or branches into a new Thread (`<leader>am`), or hand off context into a new worktree (`:PideWorktreeHandoff`).
- **PR & CI Lifecycle**: Preview, create, and update PRs with local image references, inspect PR status, checks, and review comments (`:PidePrStatus`, `:PidePrComments`), investigate failed CI logs, sync base (`merge`/`rebase`), and confirm ready, merge, reopen, or branch deletion via `gh`.

## Requirements

- **Neovim** `>= 0.12`
- **`git`** in `PATH`
- **`pi`** CLI in `PATH` (`pi --mode rpc`)
- **`gh`** (GitHub CLI, optional — required for `:PidePr*` commands)
- **macOS, Linux, or Windows** (native Windows supported; WSL counts as Linux)

## Getting Started

### Installation

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  "ljie-PI/pide",
  opts = {},
}
```

With [packer.nvim](https://github.com/wbthomason/packer.nvim):

```lua
use({
  "ljie-PI/pide",
  config = function()
    require("pide").setup()
  end,
})
```

Run `:checkhealth pide` to verify your setup.

### Quick Start

After calling `require("pide").setup()`, press `<leader>aa` or run `:PideThread` to open the active Thread. If no Workspace is active yet, an interactive picker lets you choose a Workspace mode (`Default` in place, `Managed` in a new isolated Git worktree, `External` for an existing Git worktree) or `Cancel`.

You can also open or switch Workspaces programmatically:

```lua
require("pide").setup()

local workspace = require("pide.workspace")

-- Open the current Git repository as the active Workspace
local ws = workspace.open_default(vim.fn.getcwd())

-- Or create an isolated git worktree Workspace and switch to it
local managed = workspace.create_managed({
  source_root = vim.fn.getcwd(),
  name = "feature-spike",
  branch = "feat/feature-spike",
})
workspace.switch(managed.id)

-- Switch back anytime (each Workspace owns a Tabpage)
workspace.switch(ws.id)
```

### Configuration

```lua
require("pide").setup({
  agent = {
    command = { "pi" },
    provider = nil,
    model = nil,
    thinking = nil,
    models = nil,
  },
  keys = {
    prefix = "<leader>a",
    send_key = "<C-CR>",
    composer_send_fallback = "<C-x><CR>",
  },
  subagents = {
    provider = "pide",
    extensions = nil,
    tools = nil,
    exclude_tools = nil,
    max_depth = 2,
    max_concurrency = 4,
    max_spawns_per_thread = 16,
    max_turns = nil,
    max_wall_ms = nil,
    max_tokens = nil,
    max_cost_usd = nil,
    budget_summary_timeout_ms = 30000,
  },
  background = {
    log_cap_bytes = 1048576,
  },
  plans = {
    auto_commit = true,
  },
  pr = {
    watch_interval_ms = 30000,
  },
})
```

- `agent.command`: String or list of strings invoking `pi` (`--mode rpc` is appended automatically).
- `agent.provider` / `agent.model` / `agent.thinking`: Optional defaults for new Threads (`thinking`: `"off"`, `"minimal"`, `"low"`, `"medium"`, `"high"`, `"xhigh"`, `"max"`).
- `agent.models`: Optional static list of `{ provider = "...", id = "..." }` entries for the model picker when offline.
- `keys.prefix`: Global action prefix (default `"<leader>a"`).
- `keys.send_key` / `keys.composer_send_fallback`: Primary and fallback send/save keys (set `composer_send_fallback = false` to disable the fallback).
- `subagents.provider`: Subagent execution backend (`"pide"` or `"pi-subagents"`).
- `subagents.extensions` / `tools` / `exclude_tools`: Optional string lists for explicit Pi extensions, tool allowlist, and excluded tools on native subagents.
- `subagents.max_depth` / `max_concurrency` / `max_spawns_per_thread`: Positive integer limits for subagent nesting depth, concurrent runs (excess spawns queue in FIFO order), and total spawns per Thread. On exit, Neovim flushes state and reports any still-active runs; on restart, restored subagent runs and child Threads load offline as read-only history without auto-restarting (incomplete runs are marked failed, and surviving detached processes can be stopped with `X`).
- `subagents.max_turns` / `max_wall_ms` / `max_tokens` / `max_cost_usd`: Optional per-run budget caps (positive integers, or positive number for `max_cost_usd`; `nil` disables a cap).
- `subagents.budget_summary_timeout_ms`: Timeout in milliseconds for summarizing a run after it reaches a budget cap.
- `background.log_cap_bytes`: Maximum on-disk log size in bytes retained per background command under `.pide/background/` (default `1048576`).
- `plans.auto_commit`: Enable or disable automatic per-step commits for Shared Plans (default `true`; set `false` to disable auto-commit globally).
- `pr.watch_interval_ms`: Polling interval in milliseconds for explicit `:PidePrWatch` status checks (integer `>= 5000`, default `30000`; PR status is fetched on demand unless Watch is started).

## Commands

| Command | Description |
| --- | --- |
| `:PideSend[!] [--steer\|--interrupt] [text]` | Send composer draft (or inline `[text]`) to the active Thread; `!` or `--interrupt` aborts and re-prompts; `--steer` steers a running turn. Also submits or saves an active Comment, Merge summary, PR preview, Reviewer launcher, or Extension editor. |
| `:PideRespondUi [target]` | Open the earliest pending Extension UI dialog (`confirm`, `select`, `input`, or `editor`) for the active Thread, a specified `[target]` Thread/subagent id, or any waiting Thread/subagent (or open a pending draft conflict compare/adopt prompt). |
| `:PideAttachImage [path]` | Attach an image file (`png`, `jpg`/`jpeg`, `gif`, `webp`) to the active Thread draft, or open the image picker when `[path]` is omitted. |
| `:PideReview [scope\|file]` | Open Git diff review for the active Workspace (defaults to uncommitted; accepts `branch=<ref>`, `commit=<ref>`, `merge_base=<base>..<head>`, `refs=<base>..<head>`, or `[file]`). |
| `:PideReviewScope` | Open the floating review scope picker for the active Workspace (also available in the `⋯` actions menu). |
| `:PideReviewRun [scope]` | Open the Reviewer confirmation launcher (defaults to explicit `[scope]`, current same-workspace Diff scope, or `uncommitted`) to inspect endpoints, worktree, Thread, axes, requirement, and model before launching. |
| `:PideReviewRework [review_run_id]` | Pick a historical ReviewRun and route still-dispatchable open findings for Follow-up or subagent rework. |
| `:PideReviewRereview [review_run_id]` | Pick a historical ReviewRun to verify fixes via incremental re-review (reuses the verified requirement version by default and displays changes when switched). |
| `:PideReviewToggleSide` | Toggle between `Base` and `Modified` sides in `:PideReview`. |
| `:PideReviewClose` | Close `:PideReview` and restore the previous view. |
| `:PidePlan` | Open editable Plan view (`pide://plan/<id>`) for the active Thread. |
| `:PidePlanReview [thread_id]` | Load a generated Plan doc (`.pide/plans/<thread_id>.md`) into the main workspace for review and Plan comments. |
| `:PidePrCreate [base_ref]` | Run PR preflight, compose a draft, open the PR preview editor (with repo-relative image selection, preserved Markdown image URLs, and draft/ready toggle), and push/create via `gh` after explicit confirmation (defaults to Cancel; keeps the draft open and falls back to a GitHub compare URL on failure). |
| `:PidePrStatus` | Open the PR Status panel (`pide://pr/<tab>`) showing repo, PR URL, state, review decision, mergeability, checks, review threads summary, and action availability (`R` mark ready, `M` merge, `o` reopen closed PR, `B` delete verified remote branch). |
| `:PidePrSyncBase [merge\|rebase] [base_ref]` | Preview worktree, branch, base ref, and sync mode (`merge` or `rebase`), confirm explicitly (defaults to Cancel), fetch the latest base, re-confirm if the base changed, and run the authorized merge or rebase without pushing (stops on conflicts and lists conflicted files without aborting or overwriting). |
| `:PidePrUpdate [pr_number\|ref]` | Load the current remote PR title and body into a separate PR edit float, preserve repo-relative images and hand-pasted Markdown image URLs, confirm explicitly before running `gh pr edit` (preserving your draft for comparison if the remote PR changed while editing), and re-verify the updated PR. |
| `:PidePrMerge [squash\|merge\|rebase] [pr_number\|ref]` | Run a fresh merge preflight checklist (repository, PR, refs, clean tree, local/remote HEAD match, non-draft, mergeability, review decision, checks, diff stats, local comments, and remote review threads), display blockers and unknown conditions, choose `squash`, `merge`, or `rebase` after explicit confirmation (defaults to Cancel), and verify the post-merge outcome without auto-deleting the branch or starting Watch. |
| `:PidePrComments` | Preview GitHub PR review threads and import a single comment or all comments locally (local-only; requires adding a local follow-up before dispatching to a Thread or subagent). |
| `:PidePrWatch` | Start explicit asynchronous PR and CI status polling for the active Workspace (stops automatically on terminal checks, closed/merged PR, consecutive failures, target switch, or exit). |
| `:PidePrWatchStop` | Stop the active PR and CI status Watch for the current Workspace. |
| `:PideSubagent` | Open the subagent task creation float. |
| `:PideBackground` | Open the bottom Shelf directly on the Background tasks page (`pide://background/<tab>`). |
| `:PideThread` | Open or switch to the active Thread (opens the Workspace binding picker if no Workspace is active). |
| `:PideThreadSearch [query]` | Open Thread Nav and live-filter Threads by title, Workspace name, or status. |
| `:PideThreadRename [title]` | Rename the active or Nav-selected Thread title without changing its ID or session file (prompts when `[title]` is omitted). |
| `:PideThreadDelete` | Remove an idle active or Nav-selected Thread from the list after confirmation, preserving JSONL session files and worktrees. |
| `:PideTabNext` | Switch to the next peer tab (code, Diff, Thread) in the active Workspace. |
| `:PideTabPrev` | Switch to the previous peer tab (code, Diff, Thread) in the active Workspace. |
| `:PideTab <n>` | Switch to peer tab `<n>` in the active Workspace (e.g., `:PideTab 1` to return to code). |
| `:PideWorkspaceAttach [path]` | Attach an existing Git worktree or repository as an External Workspace (prompts for `[path]` when omitted). |
| `:PideWorkspaceRename [name]` | Rename the active Workspace display name without moving its directory (prompts when `[name]` is omitted). |
| `:PideWorkspacePark [id\|name]` | Park (settle) a Managed Workspace without archiving or deleting its worktree/history (Managed Workspaces also auto-settle on verified merged/closed PRs when idle and clean; Default and External cannot be parked). |
| `:PideWorkspaceReactivate [id\|name]` | Reactivate a settled Workspace by id, display name, or picker without stealing focus (also reactivates automatically on switch, file save, new message, or task start). |
| `:PideWorkspaceArchive[!]` | Archive the active Workspace and hide its tab; displays active tasks for confirmation unless `!` is passed. |
| `:PideWorkspaceRestore [id\|name]` | Restore an archived Workspace by id, display name, or interactive picker. |
| `:PideWorktreeHandoff [branch]` | Create a Managed worktree from the active Thread carrying a structured handoff context (summary, source links, plan, comments, conflicts, assumptions, acceptance criteria) and open a dedicated execution Thread. |

## Keymaps

### Global Prefix (`<leader>a`)

Pressing `<leader>a` in Normal or Visual mode opens a floating action guide.

| Key | Action |
| --- | --- |
| `<leader>aa` | Open or switch to the active Thread (opens Workspace picker if unbound) |
| `<leader>ac` | Add or inspect a comment at cursor / Visual selection |
| `<leader>as` / `<leader>aS` | Selection quick-ask (Follow-up / Steer) without leaving the editor |
| `<leader>ad` | Open Diff review (`:PideReview`) |
| `<leader>ar` | Open Reviewer launcher confirmation UI (`:PideReviewRun`) |
| `<leader>aR` | Toggle Comment Dock |
| `<leader>aL` | Toggle Thread Nav panel |
| `<leader>aq` | Toggle bottom Shelf (Queue / Background) |
| `<leader>at` | Toggle Thread Tree |
| `<leader>am` | Open Merge wizard |
| `<leader>aM` | Open Thread Model & Thinking picker |
| `<leader>ap` | Open Plan doc for review |

### Composer & Editor Send Keys

Insert-mode `<CR>` stays a normal newline by default.

| Key / Command | Action |
| --- | --- |
| `<C-CR>` | Send / save (Normal & Insert; works in terminals supporting enhanced keys) |
| `<C-x><CR>` | Fallback send / save (Normal & Insert; works in any terminal) |
| `:PideSend` | Command fallback |

### Buffer-Local Keys

| View | Keys |
| --- | --- |
| **Thread transcript** | `i` focus composer · `<Tab>`/`<S-Tab>` switch Thread within Workspace · `n`/`N` native Vim search · `a` attach/manage images · `r` withdraw queued prompt · `f` fork · `s` split skill into subagent · `P` open Plan view · `X` stop subagent run · `.` actions menu (`n` new Thread, context refs, `:PideTabPrev`/`:PideTabNext`/`:PideTab 1` back to code/Diff) · `<CR>` expand context summary or jump to `file:line` · `gf` jump to `file:line` |
| **Thread composer (`pide://composer/<id>`)** | `<C-CR>` / `<C-x><CR>` send (Normal & Insert) · Normal `<C-x>f` add Workspace File · `<C-x>b` add Normal Buffer · `<C-x>d` add Diagnostics · `<C-x>g` add Git Diff · `<C-x>r` manage/inspect/remove selected refs (also via `⋯` menu or clicking `refs(N)` in winbar; Insert `<C-x>` completion stays native) |
| **Plan view (`pide://plan/<id>`)** | `j`/`k` move · `g` edit goal · `a`/`A` add item/loose item · `e` edit item · `c` edit completion · `x` set status · `b` edit `blocked_by` · `m` move item/loose · `d` remove item · `s` dispatch item to subagent · `S` dispatch all unblocked items · `q`/`<Esc>` back |
| **Thread Nav (`pide://nav/<tab>`)** | `j`/`k` move · `/` live filter · `<Esc>` clear filter / close · `<CR>` open · `R` rename · `D` remove idle Thread · `X` stop subagent run · `q` close |
| **Bottom Shelf (`pide://queue/<tab>` ⇄ `pide://background/<tab>`)** | `j`/`k` move · `<Tab>`/`1`/`2` switch Queue ⇄ Background · `r` withdraw / `d` remove / `D` clear (confirm) / `m` reroute lane / `y` copy (Queue) · `<CR>` view bounded log / `X` stop task (Background) · `q`/`<Esc>` close |
| **Comment Dock** | `j`/`k` move · `<Space>` select · `e` edit/follow-up · `T` target Thread · `s`/`S` batch-send (Follow-up/Steer) · `a` dispatch subagent (combined/fan-out or review finding) · `<CR>` jump & view · `t` open Thread · `r`/`R` resolve/reopen · `d` dismiss · `q`/`<Esc>` close |
| **Comment float** | `e` edit/follow-up · `r`/`R` resolve/reopen · `t` open Thread · `q`/`<Esc>` close |
| **`:PideReview` (read-only pane)** | `<Tab>` toggle Base/Modified · `]f`/`[f` next/prev file · `a` dispatch fix subagent for review finding · `R` open Reviewer launcher · `q` close |
| **Reviewer launcher (`:PideReviewRun`)** | `j`/`k` move · `<CR>`/`e` edit scope/worktree/Thread/requirement/model/thinking or launch · `<Space>` toggle worktree/axes · `<C-CR>`/`<C-x><CR>`/`:PideSend` launch · `q`/`<Esc>` cancel |
| **Thread Tree** | `j`/`k` move · `<CR>`/`<Space>` expand history · `p` preview · `f` fork · `s` spawn subagent from node · `m` merge · `X` stop subagent run · `q`/`<Esc>` back |
| **Merge Wizard** | `j`/`k` move · `<Space>` toggle source/attachment · `o`/`<Tab>`/`l`/`h` expand/collapse branches · `c`/`C` set/add cutoff · `a` attachments · `v` toggle comparison · `w` target workspace · `M`/`T` model/thinking (Steps 2–3) · `e` edit summary · `b`/`<BS>` back · `<CR>` next/confirm · `q`/`<Esc>` cancel |
| **PR Status panel (`pide://pr/<tab>`)** | `j`/`k` move · `r` refresh · `w` toggle Watch · `c` preview/import review comments · `i` inspect failed CI check & choose Follow-up/Subagent/Cancel · `s` confirm & sync base (`merge`/`rebase`) · `e` edit existing PR title & body · `R` mark ready · `M` merge · `o` reopen · `B` delete remote branch · `<CR>` run focused item · `q`/`<Esc>` close |
| **PR Preview / Edit float** | `<C-x>d` toggle draft/ready (Create only) · `<C-x>m` pick local repo-relative image media (no external upload; preserves hand-pasted Markdown image URLs) · `<C-CR>`/`<C-x><CR>`/`:PideSend` authorize & submit/update · `<Esc>` cancel |
| **Subagent creation float** | `j`/`k` move · `<CR>`/`e` edit or pick (including source Thread, branch/cutoff, workspace) · `<Space>` toggle/cycle · `<C-CR>`/`<C-x><CR>`/`<C-s>` spawn · `q`/`<Esc>` cancel |

For full help inside Neovim, run `:help pide`.

## License

[MIT](LICENSE)
