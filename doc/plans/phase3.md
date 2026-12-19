# pide.nvim 阶段三实施计划（可 handoff）

## Summary

**目标**：在已完成的阶段一（核心协同闭环）与阶段二（并行执行与审查交付）之上，围绕 **Pi coding agent** 实现阶段三「Pi 完整交付与交互闭环」。分四批交付，每批可独立合入并通过 `make check` / `make test`：

- **批次一（P3-1）：AI Reviewer 交互闭环与键位重排** — `<leader>aL`/`<leader>aR`/`<leader>ar`/`<leader>ad` 键位调整、Reviewer 需求来源自动 Fallback 链、`:PideReviewRun` 及修复/增量复审交互入口。
- **批次二（P3-2）：通用 Extension UI** — 统一主 Thread 与高危子代理的 `extension_ui_request/response` 契约，渲染 `confirm`/`select`/`input`/`editor` 交互浮窗及 `notify`/`setStatus`/`setWidget`/`setTitle`/`set_editor_text` 非阻塞展示。
- **批次三（P3-3）：Queue、Thread 与 Composer 交互体验补齐** — 队列单条删除/清空/Steer ⇄ Follow-up 改道，Thread 搜索/重命名/删除，Composer 上下文引用（文件/buffer/diagnostics/git diff）插入。
- **批次四（P3-4）：完整 PR 生命周期、PR/CI 状态展示与 Workspace Settled** — `gh` 单次状态查询与按需 watch、tabline PR/CI 状态展示、同步 base/更新 title&body/PR review comments 导入与 CI 失败排查、授权交付终态操作（ready/merge/reopen/删分支）与可插拔媒体上传钩子、Workspace Settled 生命周期。

**范围基线**：本分支更新后的 `doc/prd.md`（§1–§14）与 `doc/ui.html`。

**明确非目标（本阶段不做）**：
- **不做 ACP 多后端接入**：聚焦 Pi 完整原生能力闭环，不引入多后端抽象层或能力降级矩阵；`doc/prd.md` 与 `doc/ui.html` 已同步移除 ACP 描述。
- **不做 Spec Graph 与长期知识域**：不新增 `spec/` 域或 frontmatter 关系图。
- **不做内置 Skills 体系**：不内置 12 个核心 skills，不做多生态 skill 管理器（继续原样保留用户主 Thread 的 Pi packages / extensions / skills）。
- **不做无 Git 的 Scratch Project / Scratch Workspace**：所有 Workspace 均锚定 Git 仓库或 worktree。
- **不实现 `pi-subagents` adapter**：继续维持阶段二的检测标注与共存策略。

**交付方式**：本文件写入仓库 `doc/plans/phase3.md`（git-tracked）。计划确认后按任务编号（`P3-1a` … `P3-4d`）转为 GitHub issues 并建立原生 `blocked-by` 依赖链。

---

### 关键设计决定

- **D1 保持既有 DAG 层级不变，不新增顶层封闭域**：阶段三全部能力落入现有域（`L0=0, workspace=10, background=12, subagents=15, thread=20, ui=30, comments=31, review=40, merge=40, pr=50, L4=50`），`tests/arch_guard.lua` 的 `DOMAINS` 与 `DOMAIN_RANK` 保持稳定。所有跨高→低层的只读展示/信号读取（`pr` → `ui` tabline PR/CI 徽章、`pr` → `workspace` PR 合并/关闭 Settled 判定）**统一经 `lua/pide/init.lua`（L4 组合根）注入回调**，严禁 `ui(30)` 或 `workspace(10)` 直接 `require("pide.pr")`。
- **D2 `<leader>a` 键位重排与 13 项（12 口径）硬边界**：
  - 将原 `<leader>al`（左导航）迁至 **`<leader>aL`**，原 `<leader>ar`（右侧评论栏）迁至 **`<leader>aR`**（大写 `L`/`R` 对称表示左右侧栏）；
  - 腾出的 **`<leader>ar`**（小写 `r`）绑定 **`:PideReviewRun`**（触发 AI 独立审查）；
  - 新增 **`<leader>ad`**（小写 `d`）绑定 **`:PideReview`**（打开 Diff 视图）。
  - 调整后 `M.LEADER_ITEMS` 共 13 项（`s/S` 合算为 12 项）：`a`、`c`、`s/S`、`d`、`r`、`R`、`L`、`q`、`t`、`m`、`M`、`p`。仍严禁覆盖可编辑 buffer 中任何原生 Vim 操作符（`c/C/r/gd/gt/gT/gq/gw/<C-w>`）。
- **D3 Reviewer 需求来源自动 Fallback 链**：
  - 保持底层 `review.create_review_run` / `review.update_review_run` 的持久化 schema 不变量（已落库的 `axes.spec == true` 记录必须含有效 `requirement`）；
  - 在 `review/reviewer.lua` 新增并导出 `resolve_requirement_fallback(opts)`，在 `start_reviewer_run` 与交互浮窗预填时按严格优先级解析：
    1. **显式参数**：显式传入 `requirement`（若格式非法直接报错，不静默回退）；显式设 `axes.spec = false` 则保持单轴不自动补全；显式 `requirement = false` 则跳过自动发现直接进入第 4 步；显式传入非空 `requirement_text` 构造 `{ kind = "dispatch", ref = <summary> }`。
    2. **Thread Plan**：优先取当前 Thread（及可选 `target_thread_id`）的 Shared Plan（`goal`/`items`/`loose` 非空时构造 `kind = "plan"`，附带干净的 Goal/Items/Completion 文本，**严禁泄露 `pide-plan-patch` 协议指令给只读 reviewer**）；若内存无 Plan 但 `.pide/plans/<id>.md` 存在且非空，则读取该文档作为 `kind = "plan"` 来源。
    3. **Workspace / Thread 上下文**：依次回退至 `ws.initial_prompt` → Thread 首条非空用户消息（自动剥离前置 `<pide-system-updates>` 信封、`[Plan rev=N]` 快照头并跳过纯 `/cmd`）→ Thread `included_summary` / `handoff_context`。
    4. **自动降级单轴**：上述均为空时，若 `axes.standards ~= false` 则自动降级为 `axes = { standards = true, spec = false }`，启动成功后经 `util.notify(..., vim.log.levels.INFO)` 告知用户「未关联需求来源，已仅执行 Standards 代码质量审查」；仅当调用方显式要求纯 Spec 审查（`axes = { standards = false, spec = true }`）且无来源时才报错拦截。
- **D4 通用 Extension UI 路由与统一响应出口**：
  - 修复阶段二遗留断层：`thread/adopt.lua` 的 `build_controller` 仅挂了 `respond_ui`、未挂 `extension_ui_response`，导致 `thread.extension_ui_response` 无法透传至受控子代理；同时 `thread.respond_ui` 未执行主 Thread 恢复时的 `resync_unmounted_on_resume`。阶段三统一为一个 canonical 入口（`thread.extension_ui_response` 与 `thread.respond_ui` 行为一致且 `build_controller` 同时注册），UI 层只调 `thread.extension_ui_response(thread_id, reply)`。
  - 交互浮窗（`confirm`/`select`/`input`/`editor`）**严禁抢占非活跃后台 Thread 的编辑器焦点**：
    - 仅当触发请求的 Thread 当前在主区域可见（或用户主动通过 Thread 视图 / 导航栏 / 命令打开待响应请求）时立即弹出居中 `minimal` 浮窗；
    - 后台非活跃 Thread（含高危子代理）触发 `needs_input` 时，保留 `th.pending_ui_request`、更新 Thread/Nav/winbar 的 `[Needs input]` 标注并发送一条 `vim.notify` 提示（告知切到该 Thread 或执行 `:PideRespondUi` 处理），绝不打断用户正在编写代码的窗口。
  - 响应规则严格遵循 Pi 协议与 fail-closed：
    - `confirm`：含高危/不可逆标记时默认选中 `Cancel / No`；确认返回 `{ confirmed = true }`，拒绝返回 `{ confirmed = false }`，`Esc` 返回 `{ cancelled = true }`。
    - `select`：`Enter` 返回 `{ value = <selected> }`，`Esc` 返回 `{ cancelled = true }`。
    - `input` / `editor`：提交返回 `{ value = <text> }`，`Esc` 返回 `{ cancelled = true }`；`editor` 使用多行 scratch 浮窗，复用 `send_keys`（`<C-CR>` / `<C-x><CR>` / `:PideSend`）提交。
    - 用户直接发送新的 Steer / Follow-up 或执行 Stop / Compact / Interrupt 时，若对应 Thread 存在打开中的 Extension UI 浮窗，自动静默关闭浮窗并清掉挂起请求（与 PRD §5.2 对齐）。
- **D5 非阻塞 Extension UI 通知承载**：
  - `notify`：按请求级别映射到 `vim.log.levels`（`info`/`warn`/`error`）调用 `util.notify`。
  - `setStatus`：按 `(thread_id, key)` 存入 `ui/extension_ui.lua` 内存状态表（值为空/`nil` 删除），以紧凑摘要段渲染进该 Thread 的 transcript winbar（超宽自动截断，不挤占 `#1/#2` 与 `评论(n)`）。
  - `setWidget`：按 `(thread_id, key)` 存入内存表，在 Thread transcript 顶部/底部只读状态区渲染（或收起时记入 winbar 提示），**绝不写入 `th.messages` 或污染持久化 transcript JSONL**。
  - `setTitle`：更新 Thread 展示后缀/标题缓存（不覆盖用户手动重命名或 session 文件名）。
  - `set_editor_text`：写入该 Thread 的 `composer_draft` 并刷新 composer buffer；若用户当前正在该 composer 窗口处于 Insert 模式或已有未保存手动编辑且 `force ~= true`，保留用户草稿并发出通知，避免无声覆盖用户输入。
- **D6 Queue 完整操作与系统队列铁律**：
  - 新增 `remove_queue_item`（删除单条并按需回滚关联评论状态，**不**把正文回填到 `composer_draft`）、`clear_user_queue`（清空全部 `steering` + `follow_up`，可选回滚评论与回填草稿策略，默认删除清空不回填；与 Stop/Compact 的“排空回填草稿”明确区分）、`reroute_queue_item`（在 `steering` ⇄ `follow_up` 之间移动单条并调用 `resync_client` 重同步 Pi 队列）。
  - **铁律不变**：上述任何操作均不得修改或清空 `th.queue.system`。
- **D7 Thread 搜索、重命名与删除边界**：
  - `thread.rename(thread_id, title)`：仅改 `th.title` 并持久化 `threads.json`，刷新 tabline/nav/winbar，不改 `th.id` 与 `.pide/sessions/` 文件名。
  - `thread.delete(thread_id, opts)`：若 Thread 为 `running`/`needs_input` 或存在活跃绑定子代理 run，默认拒绝并返回原因（仅显式 `force = true` 时先 stop 再删除）；删除时清理内存记录、tabline 页签与 scratch buffer，持久化 `threads.json`；**绝不删除其他关联 Thread、绝不删除 git worktree 或代码文件**，是否删除孤立 `.pide/sessions/<file>` 默认保留（或显式 `purge_session = true` 才删，避免破坏作为其他 Thread 祖先的谱系 session 文件——若该 `session_file` 被同 workspace 其他 Thread 的 `parent_id`/`entry_lineage`/`merge_record` 引用，永远禁止物理删除文件）。
- **D8 Composer 上下文引用机制**：
  - 复用 `th.composer_refs` 与现有的 `selection_ask` / 队列撤回保留去重机制；新增 `ui/composer_context.lua`，在 `pide://composer/<id>` 内提供局部动作（如 `<C-x>f` 文件、`<C-x>b` buffer、`<C-x>d` diagnostics、`<C-x>g` git diff，以及 `⋯` 菜单入口）把结构化引用加入 `th.composer_refs` 并在 composer winbar 显示 `refs(N)`；发送时由 `thread` 按预算裁剪拼装成紧凑上下文块附带发送，单次引用设字节上限（避免把大文件或整仓 diff 爆撑上下文），撤回队列项时引用自动还原去重。
- **D9 PR 生命周期与“单次拉取 / 显式 Watch / CI green ≠ 可 merge”**：
  - `pr/status.lua` 默认采用**单次按需拉取**（`refresh(ws_id)`），缓存于内存（可选短 TTL 防 tabline 重绘抖动，如 30s 内不重复 spawn `gh`，且 tabline 渲染路径**永不阻塞执行外部命令**，仅读取已缓存快照 + 异步刷新）。
  - 只有用户显式执行 `:PidePrWatch`（或在 PR 状态面板主动开启 Watch）时才启动 `uv.new_timer()` 轮询，默认间隔可配（如 `pr.watch_interval_ms = 30000`），进入终态（checks 全部完成且无 pending、或 PR merged/closed）自动停表，支持 `:PidePrWatchStop` 随时中止，且注册 `VimLeavePre` 与 `pr.reset()` 清理句柄。
  - **独立核查门禁**：执行 `gh pr merge` 授权前，preflight 必须独立检查：工作区干净（无未提交修改）、本地 HEAD 与远端分支一致（无未推送提交）、分支无 merge conflict（`mergeStateStatus` 非 `DIRTY`/`CONFLICTING`）、非 draft 状态，并把完整变更摘要（文件数、增删行、未解决本地 `[C-<id>]` 评论数、远端未解决 review threads 数、checks 摘要）展示在授权确认浮窗中——即使 CI 全绿，只要存在冲突/未推送改动/阻断项仍明确提示并默认停在 Cancel。
  - **全部写操作 fail-closed**：`sync_base`（涉及本地 git merge/rebase）、`update_pr`、`mark_ready`、`merge_pr`、`reopen_pr`、`delete_remote_branch` 均要求 `authorized = true`，交互入口全部经确认浮窗（默认 Cancel/Deny）；不引入任何 token 管理，完全复用 `gh` CLI 认证。
- **D10 PR 远端 Review Comments 与本地 `[C-<id>]` 闭环**：
  - 通过 `gh api` 拉取当前 PR 的行级 review comments（含 `id`、`path`、`line`/`original_line`、`diff_hunk`、`body`、`author`、`in_reply_to_id`、`resolved` 状态）；
  - 允许用户在 PR 面板预览并选择导入为本地 `[C-<id>]` 评论（复用 `comments.create_reviewer_finding` 风格：`persisted = "sent"`、`confirmation = "pending"`、`origin = "pr_review"`、记录 `pr_comment_id` 防重复导入），导入后自然接入现有 Comment Dock 追问、分批投递、子代理 fan-out 与 Resolved 闭环；回复回传远端 PR（可选 `gh api` reply）需显式授权，绝不自动向 GitHub 刷评论。
- **D11 PR UI 媒体外链上传的可插拔安全策略**：
  - 新增可选配置 `pr.media_uploader`（`nil | fun(abs_path: string, ctx: table): string|nil, string|nil` 或外部命令模板 `string[]`），默认 `nil`；
  - `pr.media_uploader == nil` 时沿用阶段二行为（仅引用仓库内相对图片路径）；配置后在 `pr/preview.lua` 选图时可触发上传并将返回的 HTTPS URL 写入 PR body 的 UI 媒体段（严格校验返回值为 `https://` URL，失败降级提示不丢稿，绝不在代码或配置默认值中内置第三方图床或凭据）。
- **D12 Workspace Settled 生命周期与防误回收铁律**：
  - 在 `.pide/artifacts/workspace.json` 扩展持久化字段：`settled`（boolean）、`settled_at`（unix ts）、`settled_reason`（`"pr_merged" | "pr_closed" | "idle" | "manual"`）、`last_activity_at`（unix ts）；
  - **永不自动回收/自动 Settled 的硬边界**：`ws.kind == "default"` 与 `ws.kind == "external"` **永不自动进入 Settled、永不自动回收或删目录**（仅允许用户显式对 Managed 执行 park/archive，或对非 Default 执行手工 park 标记；Default 禁止 park/archive 或仅明确提示拒绝）；
  - **自动进入条件（仅限 Managed Workspace）**：
    1. 关联 PR 状态变为 `MERGED` 或 `CLOSED`（由 `init.lua` 注入 `pr_state_provider` 通知 `workspace`），且当前无活跃 Thread / Subagent / Background 任务；
    2. 距离 `last_activity_at` 超过 `workspace.settled_idle_days`（默认 `7`，设为 `false` 可关闭空闲自动 Settled），且当前无活跃任务与未提交脏改动（有未提交变更时不自动 park，避免误隐藏 WIP）。
  - **自动再激活条件**：对该 Workspace 发起新消息、在其中保存文件（`BufWritePost`）、启动后台命令/子代理、或用户显式切换/恢复时，自动清除 `settled` 并刷新 `last_activity_at`，发射 `workspace_reactivated` 事件；
  - **Settled 与 Archived 的语义区分**：`settled` 表示“已完成/闲置可收起（parked）”，不删除 worktree、不销毁任何会话/评论数据，在 tabline 折叠/降噪展示并可一键恢复或再激活；`archived` 仍保留原有强归档语义（归档前必须展示所有活跃任务并确认）。

---

## 背景与现状

阶段一与阶段二已全部合入（基线提交 `22227d8`，`make check` 0 警告，`make test` 全绿，113 个 Lua 模块 + 22 个测试文件）：

- **已有且可直接复用**：
  - L0：`config`、`lifecycle`、`process`、`transport_pi`（已实现 `extension_ui_response` 校验与单向帧发送、多播 `subscribe`）、`util`。
  - L1：`workspace`（Default/Managed/External、rename/archive/restore、git 状态、`initial_prompt`）、`background`（进程监管、有界日志、重启恢复）、`subagents`（native provider、预算监管、高危 `extension_ui_request` 分类与暂停等待 `respond_ui`）、`thread`（双缓冲、队列、`queue.system`、Shared Plans、`.pide/plans/`、`ui_requests.lua` 分类与 `needs_input` 态）。
  - L2：`ui`（`floats` 含 `open`/`open_anchored`/`open_picker`/`open_input`、`panel`、`list`、`tabline`、`nav`、`shelf`、`views`、`view_stack`、`send_keys`）、`comments`（多轮 `[C-<id>]`、Dock、relocate、fan-out）。
  - L3：`review`（`:PideReview` / `:PideReviewScope`、`ReviewRun`/`Finding`、`reviewer.lua`、`fix_loop.lua`）、`merge`（Common-prefix + Handoff、worktree 交接）。
  - L4：`pr`（`preflight`、`body`、`gh`、`preview`、`:PidePrCreate`）、`init`、`keys`、`menus`、`health`、`plugin/pide.lua`。
- **现存主要断层（阶段三要补齐）**：
  1. `review/reviewer.lua` 引擎完整但无用户触发命令/快捷键，且无需求来源时直接报错拒绝；
  2. `thread/ui_requests.lua` 与 `subagents/autonomy.lua` 已发出 `needs_input` / `extension_ui_notification` 事件，但 `ui/` 完全没有消费者与弹窗渲染，且 `thread/adopt.lua` 漏接 `extension_ui_response`；
  3. Queue Shelf 只能 `r` 撤回队首、不能删单条/清空/改道；Thread Nav 只能打开与停子代理、不能搜索/重命名/删除；Composer 只能附图片、不能插文件/buffer/diagnostics/git diff 引用；
  4. `pide.pr` 仅做创建链路，缺少 PR 状态查询/watch、tabline PR/CI 展示、同步 base、更新 PR、PR review comments、CI 排障、授权交付终态操作及媒体上传钩子；
  5. `workspace` 缺少 Settled 生命周期与自动再激活机制。

---

## 全局不变量

1. **架构 DAG 零违规**：`tests/smoke.lua`（`tests/arch_guard.lua`）持续强制封闭域边界与无环层级；`ui(30)` 与 `workspace(10)` 永不直接 `require("pide.pr")`，跨层读取只走 L4 `lua/pide/init.lua` 回调注入。
2. **代码中心与焦点保护**：后台 Thread 的 `needs_input`、异步 PR/CI 状态刷新、自动 Settled 判定**绝不抢走用户当前代码窗口焦点**，绝不覆盖带 `[+]` 未保存修改的编辑 buffer。
3. **非阻塞渲染路径**：`tabline`、`winbar`、Panel 渲染路径永不执行同步 `gh` / `git fetch` 网络命令；所有远端命令走异步执行并写缓存后再触发重绘。
4. **高危操作一律 Fail-Closed**：高危 `extension_ui_request` 确认、`gh pr ready`/`merge`/`reopen`/删远端分支、本地 `sync_base`、远端发 PR 回复、强删运行中 Thread 均默认停在 Cancel/Deny，无显式授权零副作用。
5. **只读 Workspace 护栏**：只读或已关闭 Workspace 拒绝所有持久化写入（`reviews.json`、`threads.json`、`comments.json`、`workspace.json`）。
6. **`queue.system` 隔离**：用户队列删除、清空、改道、撤回均不得影响 `th.queue.system`。
7. **键位边界干净**：可编辑代码/Diff/Plan buffer 仅暴露 `<leader>a…` 13 项前缀键，绝不覆盖原生 Vim 操作符；单字符短键严格限定在 pide 只读面板与浮窗内。

---

## 批次一（P3-1）：AI Reviewer 交互闭环与键位重排

- **P3-1a 键位重排与全局入口更新**
  - `lua/pide/keys.lua`：`l` → `L`（Toggle Left Thread Nav）、`r` → `R`（Toggle Comment Dock），新增 `d`（Open Git Diff Review `:PideReview`）与 `r`（Run AI Code Review `:PideReviewRun`）；更新头部注释与 guide 布局。
  - `plugin/pide.lua`：注册 `:PideReviewRun [scope]`、`:PideReviewRework`、`:PideReviewRereview`。
  - `lua/pide/menus.lua`：在 `review` 分组补充 `Run AI Code Review`、`Route review findings (rework)`、`Incremental re-review` 菜单项；`:PideReview` 只读窗格补充局部键（如 `R` 发起/复审）。
  - 同步更新受旧键位影响的既有测试（`tests/test_keys_nav_floats.lua`、`tests/test_comment_dock.lua` 等）。

- **P3-1b Reviewer 需求来源自动 Fallback 链**
  - `lua/pide/review/reviewer.lua` 新增 `M.resolve_requirement_fallback(opts)` 并经 `lua/pide/review/init.lua` 导出（按 D3 四级优先级：`explicit` / `requirement_text` → Thread Shared Plan / `.pide/plans/<id>.md` → Workspace `initial_prompt` / Thread 初始用户消息（剥离系统信封与纯 `/cmd`）/ handoff 摘要 → 自动降级 `axes = { standards = true, spec = false }` 并提示）。
  - `start_reviewer_run` 接入 `resolve_requirement_fallback`，返回 `requirement_resolution` 元数据，仅在实际启动成功后发出降级通知；保持 `create_review_run` 底层 schema 校验与 `axes = { standards = false, spec = true }` 无来源拦截不变；UTF-8 安全截断（`vim.fn.strchars` / `vim.strcharpart`），绝不泄露 `pide-plan-patch` 协议指令。

- **P3-1c Reviewer 交互浮窗与 Rework / 增量复审入口**
  - 新增 `lua/pide/review/run_ui.lua`（经 `review/init.lua` 导出 `open_reviewer_launcher`、`open_rework_picker`、`open_rereview_picker`）：
    - **启动浮窗（`:PideReviewRun` / `<leader>ar`）**：复用 `ui.floats`，展示并允许编辑/切换：Scope（默认复用当前打开的 `:PideReview` scope，否则 `uncommitted`）、审查轴（`Standards + Spec` / `Standards only`）、需求来源（默认自动调用 `resolve_requirement_fallback` 预填来源标签与摘要文本，允许用户编辑自定义需求或清空为 Standards-only）、模型/thinking；按 `<C-CR>` / `<C-x><CR>` / `<CR>` 启动审查并通知结果（结束后 Findings 自动落成 `[C-<id>]` 评论并提示可在 `<leader>aR` Comment Dock 查看）。
    - **Rework / 增量复审入口**：当当前 Workspace 存在已完成 `ReviewRun` 时，提供选择器选择历史 run 触发 `route_rework`（Follow-up 回原 Thread 或新子代理）或 `start_incremental_rereview`。

---

## 批次二（P3-2）：通用 Extension UI（Pi `extension_ui_request` 完整闭环）

- **P3-2a Thread / Subagent 统一响应契约与事件流**
  - 修复 `lua/pide/thread/adopt.lua` `build_controller` 缺失 `extension_ui_response` 回调的断层（同时绑定 `extension_ui_response` 与 `respond_ui` 指向 `subagents.respond_ui(run_id, reply)`）。
  - 统一 `lua/pide/thread/init.lua` 的 `extension_ui_response` 与 `respond_ui`（保持向后兼容，均执行 `agent.validate_ui_reply` 校验、状态回切 `running`、`resync_unmounted_on_resume` 与失败回滚），并在成功响应或用户取消/覆盖发送时发出 `ui_request_resolved` 事件供 UI 层同步关闭浮窗。
  - 在 `lua/pide/thread/ui_requests.lua` 补充对 `set_editor_text` 的安全草稿写入回调与请求结构规范化（保留原始 `id`/`method`/`title`/`message`/`options`/`placeholder`/`prefill`/`level`/`key`/`value` 等字段）。

- **P3-2b 交互式对话框浮窗渲染器（`lua/pide/ui/extension_ui.lua`）**
  - 订阅 `thread.on_event` 的 `needs_input`、`ui_request_resolved`、`status_changed`、`aborted`、`agent_end`、`error` 事件。
  - 实现 4 种阻塞对话框渲染（统一 `style = "minimal"` 浮窗 + 底部按键提示 + 关闭精确归还焦点）：
    - `confirm`：标题 + 正文摘要 + `[Yes / Confirm]` / `[No / Deny]` / `Esc Cancel`；高危请求（含子代理 `confirm_required` 或 `high_risk` 标记）高亮警告并默认光标停在 `No / Deny`。
    - `select`：支持字符串数组与 `{ label, value, description }` 选项列表，复用 `ui.floats.open_picker`，提交 `{ value = ... }`，`Esc` 提交 `{ cancelled = true }`。
    - `input`：单行输入框（支持 `placeholder` / `prefill`），复用 `ui.floats.open_input`，`Enter` 提交 `{ value = ... }`，`Esc` 提交 `{ cancelled = true }`。
    - `editor`：多行 scratch 浮窗（预填 `prefill`），绑定 `send_keys`（`<C-CR>` / `<C-x><CR>` / `:PideSend`）提交 `{ value = ... }`，`Esc` 提交 `{ cancelled = true }`；`plugin/pide.lua` 的 `:PideSend` 路由补充检查活跃 Extension UI 编辑器。
  - 焦点与并发保护（按 D4）：仅在对应 Thread 当前可见时自动弹出；非活跃 Thread（或后台高危子代理）仅发通知 + 更新 `[Needs input]` 徽章，用户切入该 Thread 或执行 `:PideRespondUi` 时立即弹出挂起请求；同一 Thread 收到新 Steer/Follow-up 或 Stop/Abort 时自动关闭浮窗且不发送重复响应。

- **P3-2c 非阻塞通知、Status、Widget 与 Title 展示**
  - 在 `lua/pide/ui/extension_ui.lua` 管理每 Thread 的只读非阻塞 UI 状态（`statuses[key]`、`widgets[key]`、`title_override`），在 `ui/views.lua` 的 transcript winbar 挂载紧凑 status 摘要段（带长度裁剪），在 `ui/buffers.lua` 渲染只读 widget 区块（不写入 `th.messages` 与磁盘 JSONL）。
  - `notify` 映射到 `util.notify`（自动映射级别，无静默吞错）；`set_editor_text` 安全同步 composer 草稿（用户正在 Insert 编辑时提示而不强覆盖）；`ui.reset()` 完整清理状态与监听器。

---

## 批次三（P3-3）：Queue、Thread 与 Composer 交互体验补齐

- **P3-3a Queue 队列删除、清空与 Steer ⇄ Follow-up 改道**
  - `lua/pide/thread/queue.lua` 与 `lua/pide/thread/init.lua` 新增：
    - `remove_queue_item(thread_id, lane, index_or_id)`：移除单条并回滚关联评论（首次发送退回 `draft`，追问退回追问草稿），不回填 `composer_draft`，若运行中则调用 `resync_client`。
    - `clear_user_queue(thread_id)`：清空 `steering` + `follow_up` 并回滚全部关联评论，**保持 `queue.system` 原样不动**，运行中调用 `resync_client`。
    - `reroute_queue_item(thread_id, from_lane, index_or_id)`：在 `steering` ⇄ `follow_up` 间转移单条（保留 `refs`、`attachments`、`comment_ids`、`comment_dispatches`、`dedupe_key`），运行中调用 `resync_client` 重同步顺序与 system 折叠。
  - `lua/pide/ui/shelf.lua` Queue 页新增 buffer-local 键：`d` 删除当前项、`D` 清空用户队列（确认后执行）、`m` 在 Steer ⇄ Follow-up 间改道（保留既有 `r` 撤回回填草稿），并更新头部按键提示。

- **P3-3b Thread 搜索、重命名与删除**
  - `lua/pide/thread/init.lua` 新增：
    - `rename(thread_id, new_title)`：校验非空与只读保护，更新 `th.title` 并持久化，发射 `thread_renamed` 事件（`tabline`/`nav`/`views` 订阅刷新）。
    - `delete(thread_id, opts)`：默认拒绝删除 `running`/`needs_input` 或有活跃绑定子代理的 Thread（`opts.force == true` 时先 stop 再删）；安全清理内存表、持久化 `threads.json`，发射 `thread_deleted` 事件（`tabline`/`views`/`buffers` 同步关闭页签与 wipe scratch buffer）；默认保留磁盘 session JSONL（仅当 `opts.purge_session == true` 且无任何其他 Thread 引用该 `session_file` 时才删除）。
  - `lua/pide/ui/nav.lua` 新增 `/` 搜索过滤（支持按标题、Workspace 名、状态实时筛选，`<Esc>` 清除过滤）、`R` 重命名当前选中 Thread、`D` 删除当前选中 Thread（带确认浮窗）；`plugin/pide.lua` & `menus.lua` 注册 `:PideThreadSearch`、`:PideThreadRename [title]`、`:PideThreadDelete[!]`。

- **P3-3c Composer 上下文引用插入**
  - 新增 `lua/pide/ui/composer_context.lua`：提供 workspace 文件 picker（排除 `.git`/`.pide`）、已打开普通 buffer picker、当前 buffer/workspace diagnostics 摘要收集、当前 git diff 摘要收集。
  - 将选中的引用以结构化标识写入 `th.composer_refs`（如 `file:lua/pide/init.lua`、`buf:README.md`、`diagnostics:lua/pide/keys.lua`、`git:diff`），在 composer winbar 显示 `refs(N)` 并支持查看/移除；发送时由 `thread` 展开为带字节上限（如单条 ≤4KB、总计 ≤12KB）的上下文区块附带给 Agent，队列撤回时原样还原去重。
  - 入口：composer buffer 局部键（`<C-x>f` 文件、`<C-x>b` buffer、`<C-x>d` diagnostics、`<C-x>g` git diff、`<C-x>r` 管理已选引用）+ `⋯` 菜单项，不新增 `<leader>a` 键。

---

## 批次四（P3-4）：完整 PR 生命周期、PR/CI 状态展示与 Workspace Settled

- **P3-4a `gh` 生命周期查询、PR/CI 状态缓存与 tabline 展示**
  - 扩展 `lua/pide/pr/gh.lua`（继续走可注入 `runner`，保证纯单测覆盖）：新增 `pr_view`（`gh pr view --json number,url,title,body,isDraft,state,mergeStateStatus,reviewDecision,headRefName,baseRefName,headRefOid,statusCheckRollup`）、`pr_checks`、`pr_edit`、`pr_ready`、`pr_merge`、`pr_reopen`、`run_view_failed_log`、`api`（供 PR review comments 拉取与可选回复）。
  - 新增 `lua/pide/pr/status.lua`：
    - 维护按 `ws_id` 索引的 PR/CI 状态缓存（`number`/`url`/`state`/`is_draft`/`review_decision`/`merge_state`/`checks_summary`: `{ total, passed, failed, pending }`、`fetched_at`）；
    - 默认**单次异步拉取**（`refresh(ws_id, opts)`），不阻塞主循环；提供 `get_cached(ws_id)` 供 `tabline` 零阻塞读取；
    - 显式按需 Watch（`start_watch(ws_id, opts)` / `stop_watch(ws_id)`）：仅在用户执行 `:PidePrWatch` 或在面板手动开启时启动 timer，终态自动停表，退出自动清理；
    - 发射 `pr_status_changed` 事件（供 `tabline` 重绘与 `workspace` Settled 判定订阅）。
  - `lua/pide/init.lua` 将 `pr.format_tabline_badge(ws_id)` 注入 `ui`（`tabline.format_workspace_status` 在 branch/ahead/behind 后追加如 `· PR #42 ✓` / `PR #42 ✗2` / `PR #42 ⋯` / `PR #42 draft` / `PR #42 merged`），严禁 `ui` 直接 require `pr`。

- **P3-4b PR 状态面板、同步 Base、编辑更新、Review Comments 与 CI 排障**
  - 新增 `lua/pide/pr/panel.lua`（`:PidePrStatus`，主区域只读视图或居中摘要浮窗）：清晰展示 PR 编号/URL、draft/state、review decision、merge state、checks 明细列表、未解决远端 review comments 与可用动作键。
  - 新增 `lua/pide/pr/comments.lua`：
    - 通过 `gh api` 拉取 PR 行级 review comments，解析文件路径、行号、diff hunk、作者、正文与 resolved 态；
    - 支持挑选全部或单条导入为本地 `[C-<id>]` 评论（`origin = "pr_review"`，按 `pr_comment_id` 去重防重复导入），复用 Comment Dock 批量发往 Thread 或子代理修复；
    - 可选回贴远端回复（经显式确认浮窗授权后调用 `gh api`）。
  - 新增 `lua/pide/pr/lifecycle.lua`（同步与排障部分）：
    - `sync_base(ws_id, opts)`：fetch 最新 base，检测领先/落后与潜在冲突；须显式确认授权后执行 merge/rebase，遇冲突立即停止并清晰列出冲突文件交由用户/Thread 处理；
    - `update_pr(ws_id, opts)`：拉取当前 PR title/body 载入 `pr/preview.lua` 编辑浮窗，授权后调用 `gh pr edit` 更新（支持追加截图/媒体）；
    - `investigate_ci(ws_id, opts)`：从 `statusCheckRollup` 定位失败 check / workflow run，拉取失败日志摘要并构造任务包派发给当前 Thread（Follow-up）或新建排查子代理。

- **P3-4c PR 交付终态授权操作与可插拔媒体上传**
  - 在 `lua/pide/pr/lifecycle.lua` 完成交付终态操作，**每项均要求 `authorized = true` 且交互确认默认停在 Cancel**：
    - `mark_ready(ws_id, opts)`：`gh pr ready`（先核查 draft 状态与 preflight）；
    - `merge_pr(ws_id, opts)`：执行独立合并前核查（工作区干净、本地无未推送提交、远端分支非冲突状态、非 draft、汇总变更文件/本地未解决 `[C-<id>]` 评论/远端 review threads/CI checks 状态——明确提示“CI green ≠ 可直接 merge”），用户显式选合并方式（squash/merge/rebase）并确认后执行 `gh pr merge`；
    - `reopen_pr(ws_id, opts)`：`gh pr reopen`；
    - `delete_remote_branch(ws_id, opts)`：仅在 PR 已合并/关闭或用户二次确认后删除远端分支（默认分支受保护永不删除）。
  - 新增 `lua/pide/pr/media.lua`：接入配置 `pr.media_uploader`（Lua 函数或命令模板），在 `pr/preview.lua` 选图后支持上传并返回严格校验过的 `https://` Markdown 图片链接；未配置时无痛沿用仓库内相对路径引用，上传失败告警并保留原草稿。

- **P3-4d Workspace Settled 生命周期**
  - 新增 `lua/pide/workspace/settled.lua` 并集成至 `workspace/lifecycle.lua` 与 `workspace/init.lua`：
    - 持久化 `settled`、`settled_at`、`settled_reason`、`last_activity_at` 到 `.pide/artifacts/workspace.json`；
    - 暴露 `workspace.set_pr_state_provider(fn)`（由 `lua/pide/init.lua` 注入 `pr.get_cached_status` 并在 `pr_status_changed` 时触发 `workspace.evaluate_settled(ws_id)`）；
    - 实现 `park(ws_id, opts)`（手动进入 Settled）、`reactivate(ws_id, reason)`（自动/手动再激活）、`evaluate_settled(ws_id, opts)`（按 D12 自动判定：仅 Managed、排除 Default/External、有活跃任务或未提交脏改动时不自动 Settled）；
    - 挂接活跃信号刷新 `last_activity_at` 与自动再激活：`BufWritePost`、Thread `send`/`agent_start`、Background `start`、Subagent `spawn`、用户 `workspace.switch`；
    - `tabline.lua` 对 Settled Workspace 标注 `[settled]`（归档与 Settled 区分清晰），`menus.lua` 与 `plugin/pide.lua` 注册 `:PideWorkspacePark`、`:PideWorkspaceReactivate` 与 `⋯` 菜单项；新增配置 `workspace.settled_idle_days`（默认 `7`，允许 `false` 关闭空闲自动进入）。

---

## 新增子模块边界

不新增顶层封闭域；全部新增模块归属现有封闭域内部并遵守无环与单一职责边界：

| 所属域（rank） | 新增模块 | 职责 |
| --- | --- | --- |
| `workspace/` (10) | `workspace/settled.lua` | Settled 状态判定、活动时间戳跟踪、自动/手动 park 与再激活、Default/External 防护 |
| `ui/` (30) | `ui/extension_ui.lua` | Pi `extension_ui_request` 交互浮窗（confirm/select/input/editor）与非阻塞通知/Status/Widget/Title 状态管理 |
| `ui/` (30) | `ui/composer_context.lua` | Composer 文件/buffer/diagnostics/git diff 上下文引用 picker、渲染与字节裁剪 |
| `review/` (40) | `review/run_ui.lua` | `:PideReviewRun` 启动浮窗（预填 Fallback 需求、选 scope/axes）、Rework 与增量复审选择器 |
| `pr/` (50) | `pr/status.lua` | PR/CI 单次拉取缓存、显式 Watch timer 管理、`pr_status_changed` 事件、tabline 徽章格式化 |
| `pr/` (50) | `pr/lifecycle.lua` | sync base、update title/body、mark ready、merge（含独立核查）、reopen、删远端分支、CI 失败日志排障 |
| `pr/` (50) | `pr/comments.lua` | 远端 PR review comments 拉取、去重导入本地 `[C-<id>]` 评论与授权回贴 |
| `pr/` (50) | `pr/media.lua` | 可插拔 `pr.media_uploader` 外链上传与 HTTPS URL 校验（未配置时降级仓库相对路径） |
| `pr/` (50) | `pr/panel.lua` | `:PidePrStatus` PR 生命周期交互面板（checks、review decision、comments、授权操作入口） |

> 约束：不要继续把阶段三逻辑直接堆进 `review/session.lua`、`thread/runtime.lua`、`ui/views.lua`、`pr/init.lua`；以上模块各自独立，通过既有域门面（`<domain>/init.lua`）对外暴露。

---

## 跨域接口契约（schema 与 API）

### 1. Reviewer 需求 Fallback 契约（P3-1b；`pide.review`）

```lua
---@alias PideRequirementSource
---| "explicit" | "input" | "plan" | "plan_doc"
---| "workspace_prompt" | "thread_prompt" | "thread_handoff"
---| "disabled" | "standards_only"

---@class PideResolvedReviewRequirement
---@field axes { standards: boolean, spec: boolean }
---@field requirement PideReviewRequirement|nil
---@field requirement_text string|nil
---@field source PideRequirementSource
---@field degraded boolean
---@field notice string|nil
```

- `review.resolve_requirement_fallback(opts) -> PideResolvedReviewRequirement|nil, string|nil`
- `review.open_reviewer_launcher(opts) -> table|nil, string|nil`
- `review.open_rework_picker(opts) -> table|nil, string|nil`
- `review.open_rereview_picker(opts) -> table|nil, string|nil`
- `review.start_reviewer_run(opts)` 返回表新增 `requirement_resolution: PideResolvedReviewRequirement`。

### 2. Extension UI 事件与响应契约（P3-2；`pide.thread` → `pide.ui`）

- 事件（`thread.on_event`）：
  - `{ type = "needs_input", thread_id, request, high_risk?: boolean, run_id?: string }`
  - `{ type = "ui_request_resolved", thread_id, request_id, reply?, cancelled?: boolean }`
  - `{ type = "extension_ui_notification", thread_id, method, request }`
- 响应入口（`pide.thread` 统一门面）：
  - `thread.extension_ui_response(thread_id, reply) -> boolean, string|nil`（`thread.respond_ui` 为同义别名；同时覆盖主 Thread 与经 `thread_run_binding` 受控的高危子代理）
  - `thread.pending_ui_request(thread_id) -> table|nil`
- UI 入口（`pide.ui`）：
  - `ui.open_pending_ui_request(thread_id?) -> table|nil, string|nil`
  - `ui.save_active_extension_editor() -> boolean`（挂入 `:PideSend` 路由）
  - `ui.extension_status_segment(thread_id) -> string`（供 `ui/views.lua` winbar 消费）

### 3. Queue / Thread 管理与 Composer 上下文契约（P3-3；`pide.thread` & `pide.ui`）

- `thread.remove_queue_item(thread_id, lane, index_or_id) -> table|nil, string|nil`
- `thread.clear_user_queue(thread_id) -> { count: integer, comment_ids: string[] }|nil, string|nil`
- `thread.reroute_queue_item(thread_id, from_lane, index_or_id) -> table|nil, string|nil`
- `thread.rename(thread_id, new_title) -> table|nil, string|nil`（发 `{ type = "thread_renamed", thread_id, old_title, title }`）
- `thread.delete(thread_id, opts?) -> boolean, string|nil`（`opts = { force?: boolean, purge_session?: boolean }`；发 `{ type = "thread_deleted", thread_id, ws_id }`）
- `thread.add_composer_ref(thread_id, ref) / remove_composer_ref(thread_id, ref)`（与既有 `composer_refs` 对齐）。

### 4. PR 生命周期与 L4 回调注入契约（P3-4a/b/c；`pide.pr` & `lua/pide/init.lua`）

- `pr.refresh_status(ws_id?, opts?) -> PidePrStatus|nil, string|nil`（单次拉取；`opts.async == true` 异步回调）
- `pr.get_cached_status(ws_id?) -> PidePrStatus|nil`（零阻塞，供 `tabline` 与 `workspace` 消费）
- `pr.format_tabline_badge(ws_id?) -> string|nil`（经 `init.lua` 注入 `ui`）
- `pr.open_status_panel(ws_id?) -> table|nil, string|nil`
- `pr.start_watch(ws_id?, opts?)` / `pr.stop_watch(ws_id?)` / `pr.is_watching(ws_id?)`
- `pr.sync_base(ws_id?, opts)`（需 `opts.authorized == true`）
- `pr.update(ws_id?, opts)`（打开预览编辑浮窗或提交更新，写操作需 `opts.authorized == true`）
- `pr.fetch_review_comments(ws_id?, opts?)` / `pr.import_review_comments(ws_id?, comment_ids, opts?)`
- `pr.investigate_ci(ws_id?, opts?)`
- `pr.mark_ready(ws_id?, opts)` / `pr.merge(ws_id?, opts)` / `pr.reopen(ws_id?, opts)` / `pr.delete_remote_branch(ws_id?, opts)`（均需 `opts.authorized == true`，`merge` 返回独立核查清单 `checklist`）
- `pr.on_event(fn) -> unsubscribe`（`{ type = "pr_status_changed", ws_id, status }`, `{ type = "pr_watch_stopped", ws_id, reason }`）

### 5. Workspace Settled 契约（P3-4d；`pide.workspace`）

- `.pide/artifacts/workspace.json` 新增字段：
  ```json
  {
    "settled": false,
    "settled_at": null,
    "settled_reason": null,
    "last_activity_at": 1766130000
  }
  ```
- API：
  - `workspace.set_pr_state_provider(fn)`（`fn(ws_id) -> { state?: "OPEN"|"MERGED"|"CLOSED" }|nil`，由 `init.lua` 注入）
  - `workspace.touch_activity(ws_id?, reason?)`（更新 `last_activity_at`；若原为 `settled` 则自动再激活）
  - `workspace.park(ws_id?, opts?) -> table|nil, string|nil`（手动进入 Settled；拒绝 Default）
  - `workspace.reactivate(ws_id?, opts?) -> table|nil, string|nil`
  - `workspace.evaluate_settled(ws_id?, opts?) -> boolean, string|nil`（仅针对 Managed）
  - 事件：`workspace_settled`、`workspace_reactivated`。

### 6. 新增配置项（`lua/pide/config.lua`）

```lua
workspace = {
  settled_idle_days = 7, -- positive number, or false to disable idle auto-settle
},
pr = {
  watch_interval_ms = 30000, -- positive integer >= 5000
  media_uploader = nil,      -- nil | function(abs_path, ctx) | string[] command template
},
```

### 7. Ex 命令、`<leader>a` 与局部键汇总

- **全局 `<leader>a`（共 13 项，s/S 合算 12 项）**：
  `a` Thread · `c` Comment · `s/S` Selection quick-ask · **`d` `:PideReview` (Diff)** · **`r` `:PideReviewRun` (AI 审查)** · **`R` Comment Dock（原 `r`）** · **`L` Left Thread Nav（原 `l`）** · `q` Shelf · `t` Thread Tree · `m` Merge · `M` Model · `p` Plan doc。
- **新增 Ex 命令（`plugin/pide.lua`）**：
  - `:PideReviewRun [scope]` · `:PideReviewRework` · `:PideReviewRereview`
  - `:PideRespondUi`
  - `:PideThreadSearch` · `:PideThreadRename [title]` · `:PideThreadDelete[!]`
  - `:PidePrStatus` · `:PidePrWatch` · `:PidePrWatchStop` · `:PidePrSyncBase` · `:PidePrUpdate` · `:PidePrComments` · `:PidePrMerge`
  - `:PideWorkspacePark` · `:PideWorkspaceReactivate`
- **新增 buffer-local 键**：
  - Queue Shelf：`d` 删除单条 · `D` 清空用户队列 · `m` Steer ⇄ Follow-up 改道（保留 `r` 撤回回填草稿）
  - Thread Nav：`/` 过滤搜索 · `R` 重命名 · `D` 删除
  - Composer：`<C-x>f` 文件引用 · `<C-x>b` buffer 引用 · `<C-x>d` diagnostics 引用 · `<C-x>g` git diff 引用 · `<C-x>r` 管理引用
  - `:PideReview` 只读窗格：`R` 打开 Reviewer 启动/复审选择器
  - `:PidePrStatus` 面板：`r` 刷新 · `w` 开/关 Watch · `s` Sync Base · `e` 更新 Title/Body · `c` 拉取/导入 Review Comments · `i` CI 失败排查 · `R` Mark Ready · `M` Merge · `o` Reopen · `B` 删远端分支 · `q` 关闭

---

## 状态、所有权、并发、失败与恢复语义

- **所有权**：Extension UI 展示态（活跃浮窗、status/widget 缓存）归 `ui` 域，`pending_ui_request` 权威状态归 `thread` / `subagents` 域；PR 状态缓存与 Watch timer 归 `pr` 域；Settled 状态与活动时间戳归 `workspace` 域。
- **并发与重入**：
  - 多 Thread 同时触发 `needs_input` 时，每个 Thread 各自维护独立的 `pending_ui_request`，浮窗一次只展示一个并支持按 Thread 切入响应，防止浮窗叠罗汉或把 A 的回复错发给 B（发送前二次校验 `req.id` 匹配）。
  - `pr/status.lua` 对同一 `ws_id` 合并在途 `gh` 刷新（single-flight），避免连续重绘或高频事件引发 `gh` 进程风暴。
  - `reroute_queue_item` / `remove_queue_item` / `clear_user_queue` 与正在流式的 Pi 客户端通过既有 `resync_client` 串行对账。
- **失败与恢复**：
  - `gh` 不可用/未认证/网络失败时，PR 状态面板与操作均明确报错并降级（绝不崩溃或阻塞 tabline 渲染），Watch 在连续失败达上限（如 3 次）时自动停表并通知。
  - `pr.media_uploader` 失败或返回非 `https://` URL 时拒绝插入并告警，保留预览编辑内容。
  - Neovim 重启后，Settled 状态与 `last_activity_at` 从 `.pide/artifacts/workspace.json` 完整恢复；PR 缓存与 Watch timer 不持久化（重启后按需单次拉取，不自动拉起后台轮询）；挂起的 `pending_ui_request` 随离线进程自然清空（与既有重启恢复语义一致）。

---

## 测试与验收

- **扩展既有测试与新增测试**：
  - `tests/test_keys_nav_floats.lua`：验证 13 项 `<leader>a`（`L`/`R`/`r`/`d`）与不污染原生 Vim 操作符不变量。
  - `tests/test_review.lua`：验证 `resolve_requirement_fallback` 四级优先级、Plan 不泄露 `pide-plan-patch`、无来源自动降级 Standards-only + 通知、Spec-only 仍拦截、`:PideReviewRun` 启动浮窗预填与提交、Rework/增量复审选择器。
  - 新增 `tests/test_extension_ui.lua`：覆盖主 Thread 与高危子代理的 `confirm`（含高危默认 Cancel）/ `select` / `input` / `editor`（含 `:PideSend` 提交）、后台 Thread 不抢焦点、新 Steer/Follow-up 自动取消挂起浮窗、`notify`/`setStatus`/`setWidget`/`setTitle`/`set_editor_text`（含不覆盖 Insert 编辑保护）、`adopt.lua` `extension_ui_response` 路由。
  - `tests/test_thread.lua` & `tests/test_thread_view.lua`：覆盖队列删除/清空/改道（及 `queue.system` 零破坏）、Thread 搜索/重命名/删除（活跃拦截、共享谱系 session 文件保护）、Composer 上下文引用插入与预算裁剪及撤回还原。
  - `tests/test_pr.lua`：用 mock `gh` runner 覆盖单次状态拉取、tabline 徽章注入（验证 `ui` 不 require `pr`）、Watch 启停与终态自动停表、sync base 冲突处理、update title/body、PR review comments 去重导入为 `[C-<id>]`、CI 失败日志排查、ready/merge（含“CI green 但脏树/未推送/有冲突”拦截）/reopen/删分支授权门禁、`media_uploader` 成功与失败降级。
  - `tests/test_workspace.lua`：覆盖 Settled 持久化与重启恢复、PR merged/closed 与空闲超期自动 Settled、Default/External 永不自动 Settled、脏工作区/活跃任务阻止自动 Settled、活跃事件自动再激活、手动 park/reactivate。
  - `tests/mock_pi.py`：补充模拟 `extension_ui_request`（`confirm`/`select`/`input`/`editor` 与 5 种 notification 方法）并校验收到的 `extension_ui_response` 帧。
- **架构与质量门禁**：`tests/smoke.lua`（`arch_guard`）、`make check`（`luacheck` 0 警告 + `stylua --check`）、`make test` 全绿；Windows CI 保持通过。
- **真实环境验收（mock 单测之外）**：
  - 真实 `pi --mode rpc` 触发扩展弹窗（confirm/select/input/editor）与状态通知；
  - 真实 GitHub 仓库 + `gh` CLI 完成 PR 创建 → 状态查看 → Watch → Review comments 导入 → 修复推送 → 独立核查后 Ready & Merge → Managed Worktree 自动进入 Settled。

---

## 风险与待验证

1. **键位迁移对老用户肌肉记忆的影响**：`<leader>al`/`<leader>ar` 改为 `<leader>aL`/`<leader>aR` 属于显式交互变更，需在 P3-1a 同步更新 `README.md`、`doc/pide.txt`、`<leader>a` 引导浮窗文案及所有关联测试。
2. **Pi 真实 `extension_ui_request` 负载细节**：`setWidget` / `select` 的选项结构与可选字段需在 P3-2a 开始前以当前安装的 `pi` 版本做一次快速探针确认，避免字段名偏差。
3. **远端 `gh api` PR review comments 差异**：GraphQL（可取 thread `isResolved`）与 REST（`/pulls/{n}/comments`）返回字段不同，P3-4b 实施时需确认单次请求方案，优先单条 `gh api graphql` 或 `gh pr view --json reviews,comments` 减少 API 次数。
4. **Windows timer 与子进程清理**：`pr/status.lua` 的异步 `gh` 与 Watch timer 在 `pr.reset()` 和 `VimLeavePre` 必须确保无句柄泄漏（windows-latest CI 验证）。

---

## 交接说明

1. **推荐执行顺序**：`P3-1` → `P3-2` → `P3-3` → `P3-4`。其中 `P3-1`、`P3-2`、`P3-3` 彼此无硬阻塞可按需并行；`P3-4d`（Settled 的 PR 触发联动）依赖 `P3-4a`（PR 状态缓存与事件）。
2. **单批验收**：每完成一个子任务必须保持 `make check` 与 `make test` 全绿；转成 GitHub issues 后，按 `P3-1a` … `P3-4d` 建立 `blocked-by` 依赖。
3. **不要做的事**：不引入 ACP 或抽象多后端层；不新增 Spec Graph 或内置 Skills；不新增 Scratch Workspace；不让 `ui` 或 `workspace` 直接 require `pide.pr`；不在 tabline/winbar 渲染路径做同步网络调用；不让任何高危 PR 写操作绕过显式确认；不改动 `queue.system` 的用户操作隔离边界。

---

## 文档同步清单

随各批次合入同步更新（改代码时同批更新）：

- **AGENTS.md**：如有新增配置项或 L4 注入回调约定，同步补充架构说明。
- **README.md** & **doc/pide.txt**：同步 `<leader>aL`/`<leader>aR`/`<leader>ar`/`<leader>ad` 键位、全部新增 Ex 命令与 buffer-local 键、`workspace.settled_idle_days` 与 `pr.*` 配置项、Reviewer Fallback 链、Extension UI 行为、PR 生命周期与 Settled 说明。
- **doc/prd.md** & **doc/ui.html**：阶段三前置范围（去 ACP、去 Spec Graph/Skills/Scratch、键位与 Reviewer Fallback）已随本计划先行对齐；实施中若细化局部键或交互细节，随对应批次保持一致。
- **本文件（`doc/plans/phase3.md`）**：按 AGENTS.md 约定，转化为 GitHub issues 并执行完毕后删除。
