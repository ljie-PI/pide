<p align="center">
  <picture>
    <source srcset="assets/pide.svg">
    <img src="assets/pide.png" width="128" alt="pide.nvim">
  </picture>
</p>

# pide.nvim

A native agentic IDE inside Neovim 0.12+, powered by Pi.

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
- **`pi`** CLI in `PATH`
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

1. Open Neovim inside a Git repository.
2. Press `<leader>aa` (or run `:PideThread`). If no Workspace is active yet, choose a Workspace mode in the picker:
   - **Default**: work in the current repository directory
   - **Managed**: create a new isolated Git worktree
   - **External**: attach an existing Git worktree
3. Type your prompt in the bottom composer and press `<C-CR>` (or `<C-x><CR>` / `:PideSend`) to send.
4. Switch between code, Diff, and Thread tabs with `:PideTab 1`, `:PideTabPrev`, `:PideTabNext`, or `.` inside the Thread transcript; switch across Workspaces with `gt` / `gT`.
5. Press `<leader>a` in Normal or Visual mode anytime to open the action guide (e.g. `<leader>ac` comment on code, `<leader>ad` Diff review, `<leader>ar` AI Reviewer, `<leader>aR` Comment Dock, `<leader>aq` Queue/Background shelf).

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

- `agent.command`: Command invoking the `pi` CLI (string or list of strings).
- `agent.provider` / `agent.model` / `agent.thinking`: Optional defaults for new Threads (`thinking`: `"off"`, `"minimal"`, `"low"`, `"medium"`, `"high"`, `"xhigh"`, `"max"`).
- `agent.models`: Optional static list of `{ provider = "...", id = "..." }` entries for the model picker when offline.
- `keys.prefix`: Global action prefix (default `"<leader>a"`).
- `keys.send_key` / `keys.composer_send_fallback`: Primary and fallback send/save keys (set `composer_send_fallback = false` to disable the fallback).
- `subagents.provider`: Subagent execution backend (`"pide"` or `"pi-subagents"`).
- `subagents.extensions` / `tools` / `exclude_tools`: Optional string lists to pass Pi extensions, allowlisted tools, or excluded tools to subagents.
- `subagents.max_depth` / `max_concurrency` / `max_spawns_per_thread`: Limits for subagent nesting depth, concurrent runs (excess spawns queue in order), and total spawns per Thread.
- `subagents.max_turns` / `max_wall_ms` / `max_tokens` / `max_cost_usd`: Optional per-run budget caps (`nil` disables a cap).
- `subagents.budget_summary_timeout_ms`: Timeout in milliseconds for summarizing a run after it reaches a budget cap.
- `background.log_cap_bytes`: Maximum retained log size in bytes per background command (default `1048576`).
- `plans.auto_commit`: Automatically create a commit after each completed plan step (default `true`; set `false` to disable).
- `pr.watch_interval_ms`: Polling interval in milliseconds for `:PidePrWatch` (integer `>= 5000`, default `30000`).

## Commands

| Command | Description |
| --- | --- |
| `:PideSend[!] [--steer\|--interrupt] [text]` | Send the composer draft (or inline `[text]`) to the active Thread; `!` or `--interrupt` aborts and sends immediately; `--steer` steers a running turn. Also submits or saves an active Comment, Merge summary, PR preview/edit, Reviewer launcher, or Extension editor. |
| `:PideRespondUi [target]` | Open the next pending Extension UI dialog (`confirm`, `select`, `input`, or `editor`) for the active Thread, a specific `[target]` Thread/subagent, or any waiting Thread/subagent (or open a draft conflict prompt). |
| `:PideAttachImage [path]` | Attach an image (`png`, `jpg`/`jpeg`, `gif`, `webp`) to the active Thread draft, or open the image picker when `[path]` is omitted. |
| `:PideReview [scope\|file]` | Open Git diff review for the active Workspace (defaults to uncommitted; accepts `branch=<ref>`, `commit=<ref>`, `merge_base=<base>..<head>`, `refs=<base>..<head>`, or `[file]`). |
| `:PideReviewScope` | Open the review scope picker for the active Workspace (also available in the `⋯` actions menu). |
| `:PideReviewRun [scope]` | Open the Reviewer launcher (defaults to `[scope]`, the active Diff scope, or uncommitted changes) to confirm diff range, worktree, Thread, review axes, requirement, and model before running. |
| `:PideReviewRework [review_run_id]` | Pick a past review run and send remaining open findings for Follow-up or subagent rework. |
| `:PideReviewRereview [review_run_id]` | Pick a past review run to verify committed or uncommitted fixes via incremental re-review. |
| `:PideReviewToggleSide` | Toggle between `Base` and `Modified` sides in `:PideReview`. |
| `:PideReviewClose` | Close `:PideReview` and restore the previous view. |
| `:PidePlan` | Open the editable Plan view for the active Thread. |
| `:PidePlanReview [thread_id]` | Open a generated Plan doc for reading and line-level Plan comments. |
| `:PidePrCreate [base_ref]` | Compose a PR draft and open the PR preview editor (with local image selection and draft/ready toggle); pushes and creates the PR only after confirmation, keeping your draft and providing a compare URL fallback on failure. |
| `:PidePrStatus` | Open the PR Status panel showing repository, PR URL, state, review decision, mergeability, CI checks, review comments summary, and PR actions (`R` mark ready, `M` merge, `o` reopen, `B` delete remote branch). |
| `:PidePrSyncBase [merge\|rebase] [base_ref]` | Preview branch, base ref, and sync mode (`merge` or `rebase`), fetch and sync after confirmation without pushing, and stop cleanly with a conflict list if conflicts occur. |
| `:PidePrUpdate [pr_number\|ref]` | Open the current PR title and body in an edit float (preserving local images and Markdown image URLs) and update the PR after confirmation. |
| `:PidePrMerge [squash\|merge\|rebase] [pr_number\|ref]` | Display a fresh merge checklist (checks, review status, mergeability, clean tree, unresolved comments), then choose `squash`, `merge`, or `rebase` after confirmation without auto-deleting the remote branch. |
| `:PidePrComments` | Preview GitHub PR review threads and import one or all comments locally into the Comment Dock (local-only; does not post to GitHub). |
| `:PidePrWatch` | Start background PR and CI status polling for the active Workspace (stops automatically once checks finish, the PR closes/merges, or Neovim exits). |
| `:PidePrWatchStop` | Stop active PR and CI status polling for the current Workspace. |
| `:PideSubagent` | Open the subagent task creation float. |
| `:PideBackground` | Open the bottom Shelf directly on the Background tasks page. |
| `:PideThread` | Open or switch to the active Thread (opens the Workspace picker if none is active). |
| `:PideThreadSearch [query]` | Open Thread Nav and live-filter Threads by title, Workspace name, or status. |
| `:PideThreadRename [title]` | Rename the active or Nav-selected Thread title (prompts when `[title]` is omitted). |
| `:PideThreadDelete` | Remove an idle active or Nav-selected Thread from the list after confirmation, keeping saved session history and worktrees intact. |
| `:PideTabNext` | Switch to the next peer tab (code, Diff, Thread) in the active Workspace. |
| `:PideTabPrev` | Switch to the previous peer tab (code, Diff, Thread) in the active Workspace. |
| `:PideTab <n>` | Switch to peer tab `<n>` in the active Workspace (e.g., `:PideTab 1` to return to code). |
| `:PideWorkspaceAttach [path]` | Attach an existing Git worktree or repository as an External Workspace (prompts when `[path]` is omitted). |
| `:PideWorkspaceRename [name]` | Rename the active Workspace display name without moving its directory (prompts when `[name]` is omitted). |
| `:PideWorkspacePark [id\|name]` | Park a Managed Workspace without archiving or deleting its worktree or history (Managed Workspaces also auto-park when their PR is merged or closed and clean; Default and External cannot be parked). |
| `:PideWorkspaceReactivate [id\|name]` | Reactivate a parked Workspace by id, name, or picker (also reactivates automatically when you switch to it, save a file, or send a message). |
| `:PideWorkspaceArchive[!]` | Archive the active Workspace and hide its tab; prompts to confirm if tasks are running unless `!` is passed. |
| `:PideWorkspaceRestore [id\|name]` | Restore an archived Workspace by id, display name, or picker. |
| `:PideWorktreeHandoff [branch]` | Create a new Managed worktree from the active Thread with a structured handoff summary (plan, comments, assumptions, completion criteria) and open a dedicated execution Thread. |

## Keymaps

### Global Prefix (`<leader>a`)

Pressing `<leader>a` in Normal or Visual mode opens a floating action guide.

| Key | Action |
| --- | --- |
| `<leader>aa` | Open or switch to the active Thread (opens Workspace picker if unbound) |
| `<leader>ac` | Add or inspect a comment at cursor / Visual selection |
| `<leader>as` / `<leader>aS` | Selection quick-ask (Follow-up / Steer) without leaving the editor |
| `<leader>ad` | Open Diff review (`:PideReview`) |
| `<leader>ar` | Open Reviewer launcher (`:PideReviewRun`) |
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
| **Thread composer** | `<C-CR>` / `<C-x><CR>` send (Normal & Insert) · Normal `<C-x>f` add Workspace File · `<C-x>b` add Normal Buffer · `<C-x>d` add Diagnostics · `<C-x>g` add Git Diff · `<C-x>r` manage/inspect/remove selected refs (also via `⋯` menu or clicking `refs(N)` in winbar; Insert `<C-x>` completion stays native) |
| **Plan view** | `j`/`k` move · `g` edit goal · `a`/`A` add item/loose item · `e` edit item · `c` edit completion · `x` set status · `b` edit `blocked_by` · `m` move item/loose · `d` remove item · `s` dispatch item to subagent · `S` dispatch all unblocked items · `q`/`<Esc>` back |
| **Thread Nav** | `j`/`k` move · `/` live filter · `<Esc>` clear filter / close · `<CR>` open · `R` rename · `D` remove idle Thread · `X` stop subagent run · `q` close |
| **Bottom Shelf (Queue ⇄ Background)** | `j`/`k` move · `<Tab>`/`1`/`2` switch Queue ⇄ Background · `r` withdraw / `d` remove / `D` clear (confirm) / `m` reroute lane / `y` copy (Queue) · `<CR>` view log / `X` stop task (Background) · `q`/`<Esc>` close |
| **Comment Dock** | `j`/`k` move · `<Space>` select · `e` edit/follow-up · `T` target Thread · `s`/`S` batch-send (Follow-up/Steer) · `a` dispatch subagent (combined/fan-out or review finding) · `<CR>` jump & view · `t` open Thread · `r`/`R` resolve/reopen · `d` dismiss · `q`/`<Esc>` close |
| **Comment float** | `e` edit/follow-up · `r`/`R` resolve/reopen · `t` open Thread · `q`/`<Esc>` close |
| **`:PideReview` (read-only pane)** | `<Tab>` toggle Base/Modified · `]f`/`[f` next/prev file · `a` dispatch fix subagent for review finding · `R` open Reviewer launcher · `q` close |
| **Reviewer launcher (`:PideReviewRun`)** | `j`/`k` move · `<CR>`/`e` edit scope/worktree/Thread/requirement/model/thinking or launch · `<Space>` toggle worktree/axes · `<C-CR>`/`<C-x><CR>`/`:PideSend` launch · `q`/`<Esc>` cancel |
| **Thread Tree** | `j`/`k` move · `<CR>`/`<Space>` expand history · `p` preview · `f` fork · `s` spawn subagent from node · `m` merge · `X` stop subagent run · `q`/`<Esc>` back |
| **Merge Wizard** | `j`/`k` move · `<Space>` toggle source/attachment · `o`/`<Tab>`/`l`/`h` expand/collapse branches · `c`/`C` set/add cutoff · `a` attachments · `v` toggle comparison · `w` target workspace · `M`/`T` model/thinking (Steps 2–3) · `e` edit summary · `b`/`<BS>` back · `<CR>` next/confirm · `q`/`<Esc>` cancel |
| **PR Status panel (`:PidePrStatus`)** | `j`/`k` move · `r` refresh · `w` toggle Watch · `c` preview/import review comments · `i` inspect failed CI check & choose Follow-up/Subagent/Cancel · `s` confirm & sync base (`merge`/`rebase`) · `e` edit existing PR title & body · `R` mark ready · `M` merge · `o` reopen · `B` delete remote branch · `<CR>` run focused item · `q`/`<Esc>` close |
| **PR Preview / Edit float** | `<C-x>d` toggle draft/ready (Create only) · `<C-x>m` pick local repo-relative images (no external upload; preserves hand-pasted Markdown image URLs) · `<C-CR>`/`<C-x><CR>`/`:PideSend` confirm & submit/update · `<Esc>` cancel |
| **Subagent creation float** | `j`/`k` move · `<CR>`/`e` edit or pick (source Thread, branch/cutoff, workspace) · `<Space>` toggle/cycle · `<C-CR>`/`<C-x><CR>`/`<C-s>` spawn · `q`/`<Esc>` cancel |

For full help inside Neovim, run `:help pide`.

## License

[MIT](LICENSE)
