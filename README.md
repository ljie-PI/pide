# pide.nvim

A native agentic IDE experience inside Neovim 0.12+, powered by `pi --mode rpc`.

`pide.nvim` integrates multi-thread AI coding workflows directly into Neovim's native editing model—preserving Vim's core operators, navigation, unsaved `[+]` buffers, and Tabpage isolation without overriding your muscle memory.

## Requirements & Platform Support

- **Neovim**: `>= 0.12` (verified on `0.12.6`)
- **`git`**: Required for project/worktree workspaces and `:PideReview`
- **`pi` CLI**: Required in `PATH` (`pi --mode rpc`, locked to `pi 1.4.0`)
- **Platform matrix (ADR-0005)**:
  - **Tier 1 (Verified)**: macOS / APFS, Neovim `0.12.6`, kitty-protocol terminals (Ghostty), and `tmux 3.8`
  - **Tier 2 (Expected, unverified)**: Linux with a local filesystem (unverified; promote only after local measurement)
  - **Unsupported in Phase 1**: Windows; network filesystems for `.pide/` and Pi sessions (degrades to read-only on detection)
  - **Version locks**: Neovim `>= 0.12` and `pi 1.4.0` — re-verify affected ADRs on upgrade
- **Single-writer lock**: A second live Neovim instance opening the same workspace degrades to read-only with a warning rather than corrupting `.pide/` state.

## Installation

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

Verify your environment with `:checkhealth pide`.

## Quick Start (Workspaces)

Commands and keymaps (`<leader>aa`, `<leader>ac`, `:PideReview`, etc.) operate on the **active Workspace**. After calling `require("pide").setup(...)`, open a Workspace for your Git repository:

```lua
require("pide").setup()

local workspace = require("pide.workspace")

-- Open the current Git repository as the active Default Workspace:
local ws = workspace.open_default(vim.fn.getcwd())

-- Or create an isolated Managed Workspace (git worktree) and switch to it:
local managed = workspace.create_managed({
  source_root = vim.fn.getcwd(),
  name = "feature-spike",
  branch = "feat/feature-spike",
})
workspace.switch(managed.id)

-- Switch back to an existing Workspace by ID (each Workspace owns a Tabpage):
workspace.switch(ws.id)
```

## Core Concepts

- **Workspaces & `.pide/` Storage**: Each Git repository opens as a **Default Workspace** or an isolated **Managed Workspace** (git worktree). Each workspace binds to its own Neovim Tabpage (`:tcd` isolated; switch across workspaces with native `gt` / `gT`). Workspace state lives in `<workspace>/.pide/` (`threads.json`, `comments.json`, `lock`, `artifacts/`, `plans/`, `sessions/`) with atomic writes and is automatically hidden from `git status` via `git info/exclude`.
- **Flat Per-Workspace Peer Tabs**: Code files, Thread tabs, and `:PideReview` Diff tabs share one flat per-workspace tabline (`:PideTabNext`, `:PideTabPrev`, `:PideTab <n>`), switching cleanly without re-rendering threads or clobbering unsaved `[+]` edits.
- **Dual-Buffer Thread**: Each Thread renders as two listed `nofile` scratch buffers—a read-only Markdown transcript (`pide://thread/<id>`) stacked above an editable Composer (`pide://composer/<id>`), both protected by `winfixbuf = true`. Long transcripts lazy-load the latest 500 lines, prepend history on upward scroll, degrade Tree-sitter/folds past 2,000 lines (`[TS off >2k]`), and coalesce live streaming updates to the tail without full buffer rewrites.
- **Multi-Turn `[C-<id>]` Comments**: Anchor comments to ordinary files or `:PideReview` `Base`/`Modified` diffs via sign + underline extmarks (never `virt_lines`). Pre-send relocation (ADR-0003) updates shifted ranges automatically (`anchored` / `moved` / `outdated`) while keeping `Base` comments pinned to a resolved commit SHA. Comments support batch dispatch, `[C-<id>]` reply ingestion, multi-turn follow-ups, `Resolved` exclusion, `Reopen`, and `Dismissed` cleanup.
- **`:PideReview` Diff**: Uncommitted diff review with `indent-heuristic` and `inline:char`. Uses a side-by-side `Base | Modified` wide layout when effective code width is `>= 78` columns (capped at 3 columns total with Comment Dock), and automatically switches to a single-column `Base ⇄ Modified` narrow layout below `78` columns.
- **Current-Node Fork & Thread Tree**: Fork from a Thread's current leaf into an independent Pi session (`--fork`) while keeping source history immutable. Inspect lineage and previews in `<leader>at` (`pide://tree/<id>`).
- **Same-Project Handoff Merge**: Synthesize 2+ Threads within the same Git project (same workspace, existing target workspace, or a newly created Managed Workspace) via `<leader>am` (`pide://merge`). Generates a 7-section Handoff summary (with deterministic template fallback on Pi failure/timeout), opens the merged Thread as `idle` (no auto-run), injects handoff context once on the first prompt, and never mutates source Thread histories or source repository files.

## Commands

| Command | Description |
| --- | --- |
| `:PideSend[!] [--steer\|--interrupt] [text]` | Send composer draft (or inline `[text]`) to active Thread; `!` / `--interrupt` aborts and re-prompts; `--steer` steers an active run. Also saves an active Comment or Merge summary editor float. |
| `:PideReview [file]` | Open uncommitted Git diff review for the active workspace (optionally focusing `[file]`). |
| `:PideReviewToggleSide` | Switch between `Base` and `Modified` sides in `:PideReview`. |
| `:PideReviewClose` | Close `:PideReview` and restore the pre-entry view and `diffopt`. |
| `:PideTabNext` | Switch to the next peer tab in the active Workspace. |
| `:PideTabPrev` | Switch to the previous peer tab in the active Workspace. |
| `:PideTab <n>` | Switch to peer tab `<n>` in the active Workspace. |

## Keymaps

### Global `<leader>a` Prefix (9 Entries)

Pressing `<leader>a` in Normal or Visual mode opens a **no-timeout** floating guide (dismisses only on a valid action key, `<Esc>`, an unmatched key, `WinLeave`, or tab switch).

> **Native Vim Boundary**: `pide.nvim` never overrides `c`, `C`, `r`, `gd`, `gt`, `gT`, `gq`, `gw`, or `<C-w>h/j/k/l` in code buffers.

| Key | Action |
| --- | --- |
| `<leader>aa` | Open or switch to the active Thread |
| `<leader>ac` | Add or inspect a `[C-<id>]` Comment at cursor or Visual range |
| `<leader>as` / `<leader>aS` | Selection quick-ask (`Follow-up` / `Steer`) while keeping editor focus |
| `<leader>ar` | Toggle the right-hand Comment Dock (`pide://comments`) |
| `<leader>al` | Toggle the left-hand Thread Nav (`pide://nav/<tab>`) |
| `<leader>aq` | Toggle the bottom Queue Shelf (`pide://queue/<tab>`) |
| `<leader>at` | Toggle the Thread Tree (`pide://tree/<id>`) |
| `<leader>am` | Open the 3-step Handoff Merge wizard (`pide://merge`) |
| `<leader>aM` | Open the Thread-scoped Model & Thinking picker |

### Composer & Editor Send Keys (ADR-0004)

`pide.nvim` does not guess terminal protocol support. All three send paths are always bound, and Insert-mode `<CR>` always remains a native newline:

| Key / Command | Behavior |
| --- | --- |
| `<C-CR>` | Default send / save key (`keys.send_key`, Normal & Insert) |
| `<C-x><CR>` | Unconditional fallback send / save key (`keys.composer_send_fallback`, Normal & Insert) |
| `:PideSend` | Ex command send / save fallback (works in every terminal) |

- **Banned keys**: `keys.send_key`, `keys.composer_send_fallback`, and `keys.prefix` reject `<D-...>` (macOS Cmd), `<C-s>` (XOFF flow control), and bare `<CR>` / `<Enter>` / `<Return>` (Insert-mode `<CR>` stays a native newline).
- **Winbar hints**: Composer and editor hints never claim `<C-CR>` capability when terminal support is unknown; they display guaranteed fallback hints (such as `<C-x><CR> / :PideSend`).

### Buffer-Local Keymaps

#### Thread Transcript (`pide://thread/<id>`)

> Thread buffers intentionally do **not** bind `q`; switch tabs (`:PideTabNext` / `:PideTab <n>`) to return to code.

| Key | Action |
| --- | --- |
| `i` | Focus Composer and enter Insert mode |
| `<Tab>` / `<S-Tab>` | Cycle next / previous Thread in the active Workspace |
| `n` | Create a new Thread |
| `r` | Withdraw the head queued user prompt back into Composer |
| `f` | Fork a new Thread from the current node |
| `.` | Open the Thread Actions (`⋯`) menu |
| `<CR>` / `gf` | Jump to the `file:line` citation under cursor |

#### Left Thread Nav (`pide://nav/<tab>`) & Queue Shelf (`pide://queue/<tab>`)

| Panel | Key | Action |
| --- | --- | --- |
| Left Nav | `j` / `k` | Move across Threads |
| Left Nav | `<CR>` | Open selected Thread |
| Left Nav | `q` / `<Esc>` | Close panel and restore focus |
| Queue Shelf | `j` / `k` | Move across queued `steering` / `follow_up` prompts |
| Queue Shelf | `r` | Withdraw selected queued item back to Composer / comment draft |
| Queue Shelf | `q` / `<Esc>` | Close shelf and restore focus |

#### Comment Dock (`pide://comments`)

| Key | Action |
| --- | --- |
| `j` / `k` | Move multi-line selection (never jumps code windows) |
| `<Space>` | Toggle selection for batch send |
| `e` | Edit draft or write a multi-line follow-up |
| `T` | Choose send target (Active Thread / Existing Thread / New Thread) |
| `s` / `S` | Batch-send selected comments (`Follow-up` / `Steer`) |
| `<CR>` | Jump to anchor (auto-opens `:PideReview` on `Base` side; protects dirty `[+]` buffers) and open conversation float |
| `t` | Open the comment's target Thread |
| `r` | Mark `Resolved` (excluded from future sends) |
| `R` | `Reopen` a `Resolved` comment back to `Pending` |
| `d` | `Dismiss` comment (clears extmark & Dock; preserves Thread history) |
| `q` / `<Esc>` | Close Comment Dock and restore focus |

#### Anchored Comment Conversation Float

| Key | Action |
| --- | --- |
| `e` | Edit draft or write a multi-line follow-up |
| `r` | Mark `Resolved` (excluded from future sends) |
| `R` | `Reopen` a `Resolved` comment back to `Pending` |
| `t` | Open the comment's target Thread |
| `q` / `<Esc>` | Close conversation float and restore focus |

#### `:PideReview` Read-Only Base Pane

Editable `Modified` buffers keep all native Vim keys untouched. Read-only `Base` / deleted scratch panes bind:

| Key | Action |
| --- | --- |
| `<Tab>` | Toggle between `Base` and `Modified` sides |
| `]f` / `[f` | Next / previous changed file |
| `q` | Close `:PideReview` and restore pre-entry view |

#### Thread Tree (`pide://tree/<id>`)

| Key | Action |
| --- | --- |
| `j` / `k` | Move across Thread and historical nodes |
| `p` | Toggle inline summary preview for focused node |
| `f` | Fork from the current (`★`) node |
| `m` | Open the Handoff Merge wizard |
| `q` / `<Esc>` | Pop view stack back to the previous view |

#### Handoff Merge Wizard (`pide://merge`)

| Key | Action |
| --- | --- |
| `j` / `k` | Move selection / scroll |
| `<Space>` | Toggle source Thread selection (Step 1) |
| `w` | Select target Workspace or create a new Managed Workspace (Step 2) |
| `M` | Select Model for merged Thread (Step 2) |
| `T` | Select Thinking level for merged Thread (Step 2) |
| `e` | Edit Handoff summary in a Markdown float (Step 3) |
| `b` / `<BS>` | Return to previous wizard step |
| `<CR>` | Advance step / confirm Merge |
| `q` / `<Esc>` | Cancel and pop view stack |

## Configuration

Defaults (verbatim from `lua/pide/config.lua`):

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
})
```

- `agent.command`: String or list of strings invoking the Pi RPC CLI (`pi` by default; `--mode rpc` is appended automatically).
- `agent.provider` / `agent.model` / `agent.thinking`: Optional defaults for newly created Threads (`thinking`: `"off"`, `"minimal"`, `"low"`, `"medium"`, `"high"`, `"xhigh"`).
- `agent.models`: Optional static list of `{ provider = "...", id = "..." }` fallback entries for the model picker when Pi is offline.
- `keys.prefix`: Global prefix key (default `"<leader>a"`).
- `keys.send_key` / `keys.composer_send_fallback`: Primary and unconditional fallback send/save keys for Composer and editor floats.

## Architecture

`lua/pide/` is organized into a strict 4-layer acyclic DAG enforced by `tests/smoke.lua` (`tests/arch_guard.lua`, zero exemptions):

- **L0 Host Primitives**: `config`, `lifecycle`, `process`, `util`
- **L1 Core State Domains**: `workspace/` (`pide.workspace`), `thread/` (`pide.thread`)
- **L2 UI & Comments Domains**: `ui/` (`pide.ui`), `comments/` (`pide.comments`)
- **L3 Parallel Workflow Domains**: `review/` (`pide.review`) ∥ `merge/` (`pide.merge`)
- **L4 Composition Root & Entrypoints**: `plugin/pide.lua`, `init`, `keys`, `menus`, `health`

All cross-domain callers enter strictly through `<domain>/init.lua` facades (`require("pide.<domain>")`). Repository specs and help docs remain at `doc/prd.md`, `doc/ui.html`, and `doc/pide.txt`.

## Development & Testing

```sh
make test    # Run all headless Neovim test suites (smoke guard, E2E, and perf benchmark)
make check   # Run luacheck and stylua --check across lua/, plugin/, tests/
make format  # Format all Lua files with stylua
nvim --headless -u tests/minimal_init.lua -l tests/audit_arch.lua  # Print architecture audit
```

> **Verification boundary**: Automated suites run headless Neovim against the offline `tests/mock_pi.py` RPC stub. Passing `make test` does **not** substitute for manual real-terminal key-protocol verification (ADR-0004) or live Pi model/OAuth end-to-end verification (ADR-0005).

## License

[MIT](LICENSE)
