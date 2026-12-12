# pide.nvim 阶段二实施计划（可 handoff）

## Summary

**目标**：在已完成的阶段一（核心协同闭环）之上实现阶段二「并行执行与审查交付」。分四段交付，每段可独立合入：

- **批零（B0）**：四项前置工作，阻塞后续批次——transport 下沉与事件分发、system 投递协议 spike、跨 Workspace fan-out 语义、Pi 能力面统一 spike。
- **批一（B1）**：历史节点 Fork/Clone、用量展示、Common-prefix 与混合来源 Merge、prompt 附件、文档修正。
- **批二（B2）**：subagents 与 background 域骨架、native provider、run 状态机/预算/回传/持久化、run ⇄ 子 Thread adopt、统一子代理创建流程与各入口、评论 fan-out、独立 reviewer 与修复循环。
- **批三（B3）**：Shared Plans、基础 PR 创建、Workspace 生命周期（含上下文交接）、后台命令完整能力。

**范围基线**：main 的 `doc/prd.md`（三阶段表）。`docs/update-prd` 分支（922 行、无阶段表、ThinkRail 基线）不作为基线；其中与阶段一不冲突的章节（非功能需求、Artifacts、Pi Extensions/MCP、Providers）留作阶段三输入。**`doc/ui.html` 的用法**：它只是交互意图参考与 `[Phase 2]` 标记的定位依据，行为定义以 `doc/prd.md` 条文为准；本文件引用的 ui.html 行号仅用于定位，不照搬原型的文案、布局或结构。

**非目标**：ACP 后端（阶段三）、Spec Graph、Settled 生命周期、完整 PR 生命周期、通用 Extension UI、Skills 体系；Scratch Workspace 与 PR/CI 状态展示（阶段三）；pi-subagents adapter（预留接口，不实现）；PR 截图/录屏的外链上传（阶段三，见 D21）。

**交付方式**：本文件写入仓库 `doc/plans/phase2.md`（git-tracked）。按 AGENTS.md 约定，计划具体到可执行后应转为 GitHub issues；任务编号（B0-1 … B3-6）可直接作为 issue 标题前缀与阻塞关系依据。B1-4、B2-7、B2-8 体量较大，拆 issue 时按垂直场景拆分（数据模型 / UI 入口 / 持久化 / 端到端验收各自成条），避免单次合入难以审查。

### 关键设计决定

- **D1 层级与依赖方向**：subagents 是低层独立域，rank 15，只依赖 L0（config/process/util/transport）与 workspace；它不认识 pide Thread、不读评论、不做 UI、不写谱系、不写 thread 状态与 `queue.system`，**不得 require `pide.thread` 或其内部模块**。**thread（rank 20）依赖 subagents（15）与 background（12）**：adopt、run/thread 状态同步、命令门控、`queue.system` 写入、workspace 独占检查都在 thread 域内闭合，L4 组合根保持极薄（只做注册与跨域回调）。
- **D2 rank 重排**：`L0=0, workspace=10, background=12, subagents=15, thread=20, ui=30, comments=31, review=40, merge=40, pr=50, L4=50`；`pide.transport_pi` 归 L0，`pide.pr` 是 rank 50 封闭域（与 L4 同层）。B1-0 只重排 rank、不把新域写入 `DOMAINS`；B2-0 注册 subagents 与 background 骨架；B3-4 注册 pr。
- **D3 provider 契约**：`spawn(task_package, opts) → run`、`status`、`steer`、`interrupt`、`stop`、`resume`、`result(run)`、事件订阅、`capabilities()`。**核心能力**：spawn / status / stop / result / **steer** / 预算与深度并发上限 / 去重键（steer 是核心，因为 PRD §8.3 要求预算触顶必须先内部 Steer 总结）。**可选能力**：interrupt、resume、上下文模式（fresh/fork/压缩）、独立 worktree、工具白名单、并行 fan-out。核心缺失即 provider 不可用。
- **D4 provider 选择**：配置 `subagents.provider = "pide" | "pi-subagents"`，默认 `pide`；spawn 时绑定到 run，运行中不切换；不可用时回退 native 并在创建时与 health 明确提示，不静默降级。
- **D5 run 状态机与预算**：`queued → running → completed | failed | cancelled | budget_exhausted`，触顶路径插入 `budget_summarizing`。**预算按 delta 计量**：spawn 后立即取一次 `get_session_stats` 作为基线，fork/resume 出来的 session 其 stats 含历史用量，必须减去基线。**触顶流程**：原 turn 结束 → 发内部 Steer 要求总结 → 进入 `budget_summarizing` 等待总结 turn → 总结完成即 `budget_exhausted` + `partial`；**总结超时（`budget_summary_timeout_ms`）、Steer 未被消费、或总结 turn 再次调用工具**时直接最终 abort 并标 `partial` + `summarize_timeout`/`summarize_tool_call` 原因。阈值字段 `max_turns` / `max_wall_ms` / `max_tokens` / `max_cost_usd` 与默认值见 B2-0（未配置即不启用该项）。run 状态与 thread 状态的映射见 D27。
- **D6 结果回传**：subagents 只发 `run_result` 事件（`run_id`、`parent_thread_id`、状态、摘要、证据路径、去重键、`partial` 标记），不持有 thread 句柄；**thread 域订阅该事件并调用自己的 `enqueue_system(thread_id, payload)` 写入父 thread 的 `queue.system`**；后台命令走同一通道（thread 订阅 background 事件）。**投递与触发分离：写入本身不产生模型调用**；状态查询（run registry、事件、`get_session_stats`、进程判活）也不需要 LLM。消费协议已定稿（见 `### B0-2 system 投递协议`）：复用既有非斜杠出站用户轮次 RPC（`prompt` / `steer` / `follow_up`，`role = "user"`），将未投递 `queue.system` 项折叠进 `<pide-system-updates version="1">` 头部，在匹配 `message_end` 后标已投递。
- **D7 会话与持久化布局**：子会话与 thread session **同处 `<ws>/.pide/sessions/` 的同级文件**（Pi 以 UUID 命名，`thread/fork.lua:52-79` 按文件名或 header `id` 匹配、非递归 `globpath` 正好覆盖），不使用 `<run>/` 嵌套目录，也不需要改 `fork.lua` 或给 merge 解析器加目录特判。run 元数据位置与双记录一致性见 D32。重启后未完成 run 的恢复见 D31。
- **D8 硬限制**：`subagents.max_depth = 2`、`max_concurrency = 4`、`max_spawns_per_thread = 16`；预算按 run 独立计量，不共享父 run 预算。
- **D9 绑定失败**：adopt 失败立即 stop run 并回收，记 `failed`，不留孤儿进程；父 thread 不存在时结果只写 run 记录并标 `orphaned`，事件仍发出但 thread 域不投递。
- **D10 与 pi-subagents 共存**：子进程隔离策略归 provider，pide 只守「同一 run 内只有一个编排器」；native 按 B0-4 结论采用 `-ne`（按配置叠加显式 `-e` 白名单）为主、`--tools`/`--exclude-tools` 为辅隔离扩展（单用 `--exclude-tools` 不足），主 thread 进程保持用户原样配置；采用 B0-4 确定的三层检测（`get_commands` + 静态配置 + 运行时工具层）识别是否启用并在 `:checkhealth pide` 与 Thread 视图标注；主 thread 内 agent 自发调用 `subagent` 工具只做「外部委派」可见性标记，不纳入谱系与 `queue.system`；pide 将来若向 agent 暴露派发工具，名字避开 `subagent*`、`contact_supervisor`、`structured_output`（重名会让 Pi 拒绝启动）。
- **D11 历史节点 Fork**：B0-4 已验证 `clone` + `fork{entryId}` 无法在非 `user` 节点分叉，定案采用既定退路「离线截断源 session JSONL 构造新 session」，三条硬指标全部通过，**不触发阶段二验收下调**（见 B0-4 结论）。Thread Tree `f` 统一为「从光标所在节点 fork」，子 thread 记 `parent_id` + `fork_entry_id` + `entry_lineage`，源 leaf 与 session 文件不变。
- **D12 Common-prefix Merge（含落地语义）**：离线解析各来源的 `session_file` 求最长公共前缀并提取后缀，`get_tree` 仅用于 label 与校验。**落地方式二选一并在 thread 记录中写明**：优先「从共同祖先 entry 离线截断构造新 session + 注入各来源后缀摘要」（按 B0-4 结论）；退路「空白 session + 结构化引用公共前缀（引用一次、不复制消息）」——PRD §8.4 允许「继承或引用一次」，两种都符合。来源身份与多谱系组规则见 D33。向导第 2 步按谱系分组（同源一组、标公共前缀 entry 范围与「只继承一次」，独立来源标 handoff）；第 3 步摘要三段化（公共前缀引用 / 各来源后缀结论与证据 / 冲突与未解决项）；冲突以「来源 A 结论 / 来源 B 结论 / 证据路径」呈现并标为待裁决，**不自动裁决**；合成仍走 `run_ephemeral`。**新 thread 必须记录**：全部来源 thread/branch 链接、所用策略与落地方式、纳入与排除内容、未解决冲突与假设、回到原始证据的路径、target workspace 与 backend/模型/thinking。
- **D13 用量展示**：composer winbar 模型段旁显示（形如 `model · ctx 42% · $0.37`），turn 结束与 compact 后各刷新一次，不轮询，context 使用率 ≥85% 高亮；transcript 不插用量行。thinking `max` 用 `get_available_thinking_levels` 动态获取。prompt `images[]` 附件是独立任务 B1-7（见 D30）。
- **D14 统一子代理创建流程**：所有入口只负责构造任务包，共享同一个创建流程与配置浮窗（目标、完成条件、前台/后台、模型与 thinking、角色、上下文模式、workspace、可用工具与 skills）。任务包 = `format_batch_prompt` 的 `[C-<id>]` 块（评论入口）+ run 头部（目标、完成条件、角色、可用工具与 skills、共享文件风险提示）；上下文默认 fresh。**入口清单**：评论批次（合并为一个任务 / 逐条 fan-out）、Thread Buffer `s` 拆分 skill、`⋯` 菜单 `s` 拆分 skill 派生子 Thread、Thread Tree 历史节点 `s`、另一个 thread 或其指定分支、merge 后上下文（以上随 B2-7 交付）；review item adapter 随 B2-8、plan item adapter 随 B3-0 交付。**创建浮窗落在 ui 域**（rank 30，可合法调用 thread/subagents/workspace，并被 comments/review/menus 复用）。**worker 自治边界（PRD §8.3）**：非交互子代理对可逆选择自行决策并说明原因，**不向用户弹窗阻塞**（`extension_ui_request` 需自动应答策略），仅在触及不可逆高危操作时停下等待确认。
- **D15 reviewer**：**单个 run**，Standards 与 Spec 两轴写进同一份 instructions；Spec 轴必须带「原始要求」来源（issue、plan doc、task-spec 或派发时输入），缺失则不可发起并提示；finding 不复用 `[C-<id>]` 回复解析（`comments/protocol.lua:229` 只接受本轮预期 ID），改由 pide 解析 reviewer 的结构化输出（文件、行范围、side、证据、严重度）后创建评论并分配 `C-<id>`；必须附证据（`文件:行`、运行输出或规范条款），无证据观察不进正式列表；不新增 findings 面板。**finding 评论的落库方式（定稿）**：`persisted = "sent"`、`confirmation = "pending"`、首条 `messages[1].role = "agent"`、`draft_follow_up = nil`、`origin = "reviewer"`、`target_thread_id` 指向发起审查的 thread。**不新增评论状态、也不按 `origin` 排除 `is_sendable`**：`comments/state.lua:301` 的 `is_sendable` 对 `sent` 只看 `draft_follow_up` 是否非空，因此 finding 在无追问时天然不可批量投递；用户按 `e` 追加追问写入 `draft_follow_up` 后即可用 `s/S` 发送，`mark_sent` 走 follow-up 分支追加 `messages[2]`，撤回时 `rollback_dispatch`（`:551` 起）在 `#messages > 1 and last.role == "user"` 时精准弹出追加消息并保留 finding 原文。实现上需扩展 `comments/state.lua:323` 的 `create_comment`（当前硬编码首条 `role = "user"`、`persisted = "draft"`、`confirmation = nil`）接受 role/persisted/confirmation/origin/证据参数。锚点与 ref↔ref 相关字段见 D34。
- **D16 修复循环**：返工只走 Follow-up 回原 thread 或新子 thread（不以 Steer 打断）；新增修订范围由 ReviewRun 记录决定（见 D34），**不能只存 baseline commit**：若初审包含未提交修改，仅存 commit 会让后续 baseline..worktree 同时包含原变更与修复，无法保证「只审查新增修订」。**blast radius 口径**：`workspace.extract_citations`（`workspace/source.lua:215`，扫描 `:45-87`）只从文本提取 `path:line` 标注，**不是代码引用分析**；`pide.ui.citations` 是 ui 内部模块，review/subagents 不得 require。因此 blast radius = 改动文件集合 + 对这些文件的文本 grep 命中文件 + finding 自带 citations，不做调用图分析。
- **D17 workspace 选择**：**并行 fan-out 默认独立 worktree**（对齐 PRD 16.4）；当前 workspace 仅在显式选择时使用，并在任务包中列出共享文件风险与「不要触碰未提及文件」的约束。新建 Managed worktree 以当前 HEAD 为 base ref——**源工作区的未提交修改与未保存 buffer 不会自动带过去**，因此对 uncommitted Diff 评论做 worktree 隔离时必须显式处理（见 B0-3）。
- **D18 Shared Plans**：结构化 plan 存 `thread.plan`（Group = 用户目标，Item = 可验证步骤；blocking edges、loose items）；plan doc 写 `<ws>/.pide/plans/`（`workspace/storage.lua:10` 已预留），Plan 评论复用 comments 全链路。**Agent 通道（唯一方案）**：Agent **不直接写** `thread.plan`，而是输出**带版本号的结构化 plan patch**；pide 校验 schema、blocking edges 合法性与 `in_progress` 约束后应用；每次 patch 携带 `expected_revision`，用 compare-and-swap 检测过期编辑，冲突时拒绝并要求 Agent 重新读取；**「用户优先」通过 revision 冲突实现**，不依赖操作时序。**Agent 如何获知最新版本**：每条发出的 prompt 自动附带轻量 `[Plan rev=N]` 快照（当前 revision 与条目摘要），用户编辑后下一条 prompt 即携带新 revision。**CAS 冲突后的处理**：拒绝时记入 `queue.system` 并在 Thread 视图提示，**不自动触发新一轮模型调用**（避免失败时自动重试死循环），由 Agent 在下一次自然步骤重新读取后再提交。不新增 pide 自有 Pi extension（避免与「主 thread 保持用户原样配置」冲突），B0-4 已验证无扩展 `[Plan rev=N]` + `pide-plan-patch` 围栏块方案可用（12/12 通过）。**状态区分**：主 thread 当前执行项最多一个 `in_progress`；已派发给子代理的项标 `delegated` 并带 `run_id`/`thread_id`，以兼容 PRD §12.1「可并行处理所有无阻塞步骤」。**可编辑视图**：主区域只读渲染 + buffer-local 键（不新增 leader 键，`transcript_format.lua:125` 的 `## Plan` 渲染可复用）。**plan doc 触发**：规划 turn 结束且 plan 有变更时自动生成/更新；plan doc 更新时保留旧评论快照与修订历史。Nudge 按 thread 状态分流（空闲直发、运行中排 Follow-up、等待输入不催促）。
- **D19 分步提交**：步骤开始记录 Git baseline，完成时计算真实 delta；仅当能**证明改动归属**时才自动提交。**独占检查范围**：同 workspace 内无其他活跃 background 任务、无其他活跃 subagent run、无其他运行中的 thread，**并且**能检测用户编辑与外部进程造成的变化（不能只表示「没有其他 pide 任务」）。**修改轨迹 fail closed**：Bash 等工具可写任意文件，仅靠 `tool_execution_end` 的文件路径无法形成完整写集合；出现未知写集合时必须拒绝自动提交并说明原因。证明手段至少包括：步骤执行期间 workspace 由该步骤独占、baseline 干净、pide 记录的 Agent 修改轨迹与 delta 一致、提交前再次复检。**绝不 `git add -A`**；`plans.auto_commit = false` 可整体关闭。
- **D20 Plan doc 入口**：新增 **第 11 个** leader 键 `<leader>ap`（`keys.lua:20` 的 `LEADER_ITEMS` 现有 10 项；按 `ui.html:684` 把 `s`/`S` 合算为一项的口径则是第 10 项）与 `:PidePlanReview`；同步修订 PRD 14.6、`doc/ui.html:684` 的 9 键表述与 `lua/pide/keys.lua` 头部注释，三处口径必须一致。
- **D21 基础 PR**：`gh` CLI + pide 编排——preflight（已提交、工作区状态、base 同步与冲突）→ 完整 diff 审查与最终 tree 验证（依赖 B2-8 的 ref↔ref diff 能力）→ 复用 `run_ephemeral` 按仓库 PR 模板与真实证据合成 title 与 body（Summary / Changes / Testing / Merge Danger / UI 媒体）→ **body 预览与编辑浮窗** → **pide 侧显式授权后 push**（不由 agent 自行 push）→ `gh pr create --draft|--ready`，失败给 compare URL；不引入 token 管理。需覆盖未推送分支（新 Managed branch 无 upstream）、base 冲突、dirty tree、`gh` 失败等路径。**UI 媒体来源**：用户在预览浮窗中从 workspace 内已存在的图片文件里选择，body 以仓库内路径引用；**不引入图床或外链上传**（阶段三），无媒体时省略 UI 段。**入口**为 Ex 命令 + `⋯` 菜单（不新增 leader 键）。模块归属见 D28。
- **D22 Workspace 生命周期**：External（接管已有 worktree，不移动/重命名/回收）、rename / archive / restore、状态展示（branch、base、ahead/behind、未提交变更）；**从已有或合并 thread 创建 Managed worktree**，携带 handoff 摘要与来源链接、当前 plan/task-spec、相关 comments、未解决冲突、假设与完成条件，新 worktree 中创建执行 thread，原 thread 作为设计来源保持不变；**归档前必须展示仍在运行的 thread、子代理与后台命令**；**PRD §4.3「Agent 请求在 side workspace 中执行、由用户授权后创建并启动新 thread」纳入本任务**。**UI 入口**：PRD §14.3 规定左导航仅承载 Threads、§14.6 不设 Workspace 选择器 leader 键且工作区切换由 tabline 完成，因此状态展示与 rename/archive/restore/External 挂载走 **tabline + Ex 命令 + Thread 上下文菜单**，不放左导航、不新增 leader 键。
- **D23 后台命令**：pide 自建进程监管（复用 `lua/pide/process.lua`），归属 thread + workspace，`start/list/output/stop`、有界日志与退出状态、精确停止（按任务 id，不按进程名）；结果摘要按 D6 通道写发起 thread 的 `queue.system`，不伪装成 chat session；**呈现**：底部 `shelf` 面板新增 Background 页——现有 `ui/nav.lua:204` 是单页 Queue Shelf（URI `pide://queue/<tab>`、winbar ` Queue Shelf `），需定义 Queue ⇄ Background 切页（buffer-local 键 + URI/winbar 变化）；按 PRD §9.2，后台命令的启动原因、运行状态、退出码与日志链接记录在发起 thread 的消息流、`queue.system` 回传通知或 Shelf 页中。**需同步修订 PRD §14.3 与 `doc/ui.html:722,2822`（原型把 Shelf 固定为 Queue）**。所属域见 D28，崩溃与退出恢复见 D31，持久化与恢复语义见 B3-6。
- **D24 transport 归属与事件分发**（定案）：**`lua/pide/thread/transport_pi.lua` 下沉为 L0 模块 `lua/pide/transport_pi.lua`**——它只 require `pide.config` 与 `pide.process`（`:2-3`），下沉在依赖上合法；下沉后 thread 与 subagents 平等依赖 L0，subagents 不再需要注入 spawn 工厂，也可移除 `tests/test_agent.lua` 对 `pide.thread.transport_pi` 的白盒豁免。**必须同步**：`tests/arch_guard.lua` 的 `KNOWN_MODULES`（增 `pide.transport_pi = entry("L0", "transport")`）、`WHITEBOX_TEST_ALLOWLIST`、相关 require 路径，以及 AGENTS.md 的架构说明（L0 新增 transport）。**事件分发**：client 目前只有单回调字段（`:337`）与单一分发点（`:110`），`Runtime:attach_client` 直接覆盖三个回调（`runtime.lua:351`，赋值 `:354`）——改为多播订阅（`subscribe(fn) → unsubscribe`），Runtime 订阅而非覆盖。**唯一命令写入方**：run 活跃期间由 thread 域门控（thread 依赖 subagents，可查到该 thread 绑定的活跃 run），用户侧 steer/abort/stop 需路由到 run 监管器或被拒绝。**绑定表** `run_id ↔ thread_id ↔ client` 由 thread 域维护。
- **D25 system 投递协议**（已定稿，见 `### B0-2 system 投递协议`）：`queue.system` 目前仅有持久化结构、无生产与消费实现；投递协议、去重、用户队列隔离与崩溃对账均已在 B0-2 定稿，由 B2-3 新增 `enqueue_system` 与消费链路。
- **D26 跨 Workspace fan-out 语义**（阻塞 B2）：现有 dispatch 明确拒绝跨 workspace 目标（`comments/dispatch.lua:112-125`，报错在 `:123`），因此「状态机与回复解析完全复用」对 worktree 隔离的 fan-out 不成立。必须显式区分评论所属 source workspace、子代理执行的 workspace、回复回写哪个 workspace 的评论，以及文件相对路径、base_ref 与锚点如何映射。**审查闭环**：子代理在执行 worktree B 改完并把回复回写源 workspace A 的评论后，用户在 A 的 Dock 按 `Enter` 看到的是 A 的旧代码——必须定义提示与跳转（跳到执行 worktree 的对应文件，或按 `t` 进入子 thread 审查），不能让回复与代码状态无声错位。
- **D27 run ⇄ 子 Thread adopt**（阻塞 B2）：PRD §9.2 要求子代理**即关联子 Thread**（带 `parent_id`，在主区域 Thread 选择器、左导航与谱系树中可查看切换，拥有完整 transcript）。run 不是平行于 thread 的第二套模型：**spawn 成功即由 thread 域创建子 thread 记录**（`parent_id`、`fork_entry_id`、`entry_lineage`、`origin = "subagent"`，并新增 `run_id` 字段——`thread/store.lua:30-60` 目前没有该字段），run 与 thread 双向绑定；**状态映射**：run `queued`→thread `idle`（未启动）、`running`→`running`、`budget_summarizing`→`running`、`completed`→`unread`、`failed`→`failed`、`cancelled`→`interrupted`、`budget_exhausted`→`unread` + 结果标 `partial`；transcript 以 thread 记录 + Pi session 为事实来源，run 只持有预算与监管状态；adopt 失败按 D9 处理。
- **D28 新增功能的域归属、rank 与注册**：**transport** 归 L0（`lua/pide/transport_pi.lua`）。**background** 独立域 rank 12（低于 subagents 15 与 thread 20），只依赖 L0 与 workspace；被 ui（30）读取、被 thread（20）依赖（独占检查、事件订阅写 `queue.system`）。**subagents** rank 15。**pr** 是 **rank 50 的封闭域**（与 L4 同层）：目录 `lua/pide/pr/` + `init.lua` 门面，子模块 preflight / body / preview / gh；`arch_guard` 登记 `DOMAINS`、`DOMAIN_RANK.pr = 50`、`KNOWN_MODULES` 门面条目（Rule 4b 已删除，无需登记域内边）。rank 50 的效果：L4 可 require `pide.pr` 门面但不能 require 其内部模块（Rule 2）；pr 不能 require 任何 L4 模块（`dst.domain == "L4"` 即违规）；pr 可依赖 review / merge（40）及以下所有域，review / merge 不能反向依赖 pr。**连带约束**：pr 的入口（Ex 命令、`⋯` 菜单项）必须在 L4 侧注册（`plugin/pide.lua`、`menus.lua`）并通过 `pide.pr` 门面调用，pr 内部不得 require `pide.menus` / `pide.keys` / `pide`。**注册时机在 B3-4**（B1-0 只重排 rank，不写入 `DOMAINS`）。**Plans** 数据在 `thread.plan`、plan doc 生成与同步在 `thread/plan_doc.lua`（均属 thread 域），Plan 评论归 comments 域，Plan 视图与 Plan Review 加载入口归 ui 域（`ui/plan_view.lua`）。**Reviewer** 是 subagents 的一种角色 run；ReviewRun / Finding 与 diff 范围归 review 域。**注册要求**：新域必须改 `tests/arch_guard.lua` 的 `DOMAINS`、`DOMAIN_RANK`、`KNOWN_MODULES`（门面条目），并在 `lua/pide/init.lua:55` 的 `ensure_registered()`（现顺序 `workspace → thread → ui → comments → review → merge → menus → keys`，`:61-82`）中按依赖顺序注册：`workspace → background → subagents → thread → ui → comments → review → merge → pr → menus → keys`。
- **D29 Pi 能力面统一 spike 前置**（已完成，结论见文末「B0-4 Pi 能力面统一 spike 结论」；阻塞 B1-1/B1-3/B1-7/B2-1/B2-6/B2-8/B3-0）：`clone`/`get_tree`/`get_session_stats`/`get_commands`/`get_available_thinking_levels`/`images[]`/工具隔离 flags 的行为契约统一前置到 B0-4。**已核实（Pi 1.8.0 文档与探针）**：这些 RPC 与 `fork{entryId}`/`get_entries` 均存在，**无**后台命令、**无**会话内切分支、**无** `@file` 附件；B0-4 已完成行为契约实测（session 文件独立性、entry `id`/`parentId` 结构、flags 实际效果、images 编码与撤回、stdio 断开退出行为、结构化 plan patch 可靠性、`extension_ui_request`/`response` 协议）。
- **D30 prompt 附件（images[]）**：指发给 Pi 的**图片附件**——`prompt` / `steer` / `follow_up` 都接受可选 `images` 数组，元素形如 `{"type": "image", "data": "<base64>", "mimeType": "image/png"}`（Pi 1.8.0 `rpc-commands.md`）。PRD §5.2 要求支持图片上下文，且撤回排队消息时必须连同附件与引用回填草稿；阶段一**完全没有附件实现**（全仓无 `images`/`attachment` 代码，queue 项只有 `refs`）。单列为 B1-7，范围：选图入口、编码方式、transcript 展示、排队项携带、撤回回填、持久化与 mock。**降级规则**：Pi 侧契约已由 B0-4 核实可用；若实施中发现 TUI 下选图/编码成本过高，仍可按本规则标记未完成、保留 `[Phase 2]` 标注并下调阶段二验收。
- **D31 崩溃与退出恢复协议**（阻塞 B2-4/B3-6）：POSIX 下进程默认 detached（`lua/pide/process.lua:161` `detach = not is_windows()`）。结合 B0-4 实测（`pi --mode rpc` 在 stdin EOF / stdout EPIPE 下立即中止退出，即使 POSIX detached 亦然），退出后存活与恢复按进程类别分层定义：
  - **POSIX 文件重定向后台命令（B3-6）**：保留 detached，且必须把 stdout/stderr 重定向到有界日志文件而非管道，宿主退出/崩溃后可继续存活；pide 侧现状是 `lua/pide/process.lua` 的 `spawn_system` 只把 `opts.stdout` / `opts.stderr` 交给 `vim.system`，`uv.spawn` 分支仅在 `type(opts.stdout) == "function"` 时建管道，**尚无文件重定向**，需在 B3-6 扩展（`vim.system` 不支持文件句柄则改用 `uv.spawn` + 文件 fd）。
  - **Pi RPC 子代理**：宿主退出/崩溃导致管道关闭后，`pi --mode rpc` 会立即退出，无法继续跑完 in-flight turn；因此重启恢复收窄为**只读历史 + 标「未完成」**，不自动重跑（仍保留 `pid`/`pgid`/`host`/`start_token` 探测以识别异常卡死残留进程并支持精确终止）。
  - **`.pide/` 持久化**：`threads.json`（thread 记录，含 `run_id`、`session_file`、`leaf_entry_id`、状态）、`runs.json`（run 元数据、预算、状态、父子关系、去重键、workspace、**`pid`/`pgid`/`host`/启动标识**——启动标识用于防 PID 重用）、`background.json`（命令、pid/pgid、host、启动标识、日志路径、退出状态）、`sessions/*.jsonl`（Pi session）。
  - **正常退出（`VimLeavePre`）**：不终止 POSIX detached 的文件重定向后台命令；对 Pi RPC client，因 `transport_pi.lua:12-24` 注册的 `PideAgentLeave` 目前在 `VimLeavePre` 无条件调用 `M.stop_all()`，仍需在 B0-1 给 `agent.spawn` 增加 `leave_policy = "stop" | "detach"`，防止 `VimLeavePre` 静默发出显式 `stop()`；退出前先落盘最新状态，再**明确告知仍在运行的任务**（id、角色/命令、workspace、session 或日志路径，以及后台命令继续运行 / RPC 子代理将随宿主退出中止并按只读恢复的预期）。
  - **Windows 差异**：`process.lua:161` 在 Windows 下 `detach = false`（子进程进 libuv Job Object 防孤儿树），正常退出后后台命令与子代理均终止，重启只读恢复，并在 windows-latest CI 上验证。
  - **重启对账（同项目 / 同 workspace root）**：从 `.pide/` 恢复 thread、run 与 background 记录并对账，以 `.pide/` 记录加 Pi session JSONL 为事实来源（旧 stdio 管道已断开，恢复的是记录、状态与 transcript，不是可继续对话的连接）。对仍存活的遗留进程（POSIX 文件重定向后台命令或异常残留进程）：标「失联运行中」，可继续观察其日志/session 文件或精确终止；进程已死则恢复为只读历史并标「未完成」，不自动重跑。**必须补真实崩溃恢复测试**（真实起进程、杀掉宿主、重启对账），不能只测 Lua 模块 reset。
- **D32 run 记录位置与双记录一致性**（阻塞 B2-4）：跨 worktree fan-out 存在三个 workspace 语义（评论所属 source、子代理执行 execution、父 thread 所在）。**唯一事实来源**：run 完整记录写在**执行 workspace** 的 `.pide/runs.json`（与 session 文件、子 thread 记录同处，保证进程/session/记录同生共死），字段含 `source_workspace_id`、`source_workspace_root`（跨 workspace 归一化路径，用于跨重启匹配）、`execution_workspace_id`、`parent_thread_id`、`run_id`、provider、预算、状态、去重键、结果摘要与证据路径。**父 workspace 只写索引条目**（`run_id`、`execution_workspace_id`、`execution_workspace_root`、`parent_thread_id`、状态、结果摘要、去重键、最后更新时间），索引可从执行 workspace 重建；恢复时对已打开执行 workspace 按归一化 root 匹配并读完整 `runs.json`，对索引中尚未打开的 `execution_workspace_root` 直接只读读取 `<execution_workspace_root>/.pide/runs.json` 对账状态/摘要/run 记录并清理其中已不存在的陈旧/幽灵索引项，**不一致或索引缺失/损坏时以完整记录为准并修正索引**。**跨 rank-15/20 创建与持久化顺序**：rank-15（`subagents` 域）先持久化 `queued`（排队超并发时落盘失败即回滚队列/registry/spawn 计数）→ spawn → 持久化 `pid`/`pgid`/`host`/`start_token`/`session_file` → 持久化 `running` 并发出 `prompt`；随后 rank-20（`thread.adopt_run`）创建子 thread 记录（`origin = "subagent"`、`run_id`）并调用 `subagents.set_child_thread_id(run_id, th.id)` 持久化 `child_thread_id`（落盘失败回滚 `child_thread_id` 并触发 D9 回收）；任一步失败按 D9 回收。**对账规则**：`thread.restore_workspace` 先确保 `subagents.restore_workspace` 完成，再对所有 `th.run_id ~= nil` 或 `th.origin == "subagent"` 的子 thread **仅离线同步 `session_file`（绝不调 `reconcile`/`ensure_client` 复活进程）**并标 `read_only = true`：spawn 与 adopt 之间崩溃（有 run 无 thread）按死/活进程分别标 `failed/incomplete` 或 `detached_running`；单侧崩溃（`run` 缺失或 `run.child_thread_id ~= th.id`）将子 thread 标 `failed/incomplete`，若 `run` 存在且缺 `child_thread_id` 且 workspace 可写则一并标 `run` 为 `failed/incomplete`；匹配成功的 `thread ↔ run` 同步状态（`detached_running → running`、`completed → idle`、`cancelled → interrupted`、`failed`/`budget_exhausted`/`incomplete → failed`），永不自动重启。**绑定关系的事实来源**：thread 记录是谱系事实来源，run 记录是执行事实来源，二者用 `run_id` 互指。
- **D33 MergeSourceRef 与多谱系组**（阻塞 B1-4）：现有实现按 `thread_id` 选择与去重（`merge/core.lua:98`、`wizard.lua:38`、`:131`），无法表示「同一 thread 的多个 Branch」或「指定历史节点之前的上下文」。引入来源身份：

  ```
  MergeSourceRef {
    thread_id,
    session_file,
    branch_leaf_entry_id,
    cutoff_entry_id?,
    attachments[]        -- comments / plans / artifacts / 决策日志
  }
  ```

  **多谱系组规则**：混合来源可能形成多个互不相干的谱系组，而**一个新 session 只能真实 fork 自一个共同祖先**，不能同时物理继承多个组的公共前缀。因此必须指定 **primary lineage**（物理 fork 的那一组），其余组用结构化引用或 Handoff 加入；**`primary_lineage` 默认规则**：在满足 `common_prefix_length >= 1`（同源来源数 `>= 2`）的谱系组中，确定性按 `common_prefix_length` 降序 → `#sources` 降序 → `first_source_index` 升序选出 `primary_lineage`（无共享公共前缀组时为 `nil`，整体回退 `handoff`）。`parent_id` 只表示主谱系，全部关系放 `parent_ids` / `source_refs`；**每个谱系组分别记录策略、公共前缀范围、纳入与排除内容**。向导第 1 步需支持展开/勾选 branch、截断节点与附加材料；PRD §8.4 的 Comparison First 纳入为第 2 步的对比视图，Selected Context 精确到「来源级 + 公共前缀截断点 + 附加材料 + 排除来源」，不做逐条消息挑选。
- **D34 ref↔ref 锚点模型与 ReviewRun/Finding 持久化**（阻塞 B2-8）：当前 Modified 侧固定读真实工作区（`review/diff.lua:214` 的 `open_modified_buf`、`comments/store.lua:57` 的 modified 优先 dirty buffer/磁盘），评论只有 `base_ref`（`comments/state.lua:16` 起无 `target_ref`），因此审查 `base_commit..head_commit` 时 finding 可能锚到当前工作区而非被审查的 head。**必须补**：评论新增 `target_ref` / `head_ref`（uncommitted 场景用快照 ID），ref↔ref 时 Base 与 Modified **都从 git blob 加载只读 buffer**；评论保存 `review_run_id`、`origin`、证据与 revision 信息并加入序列化（`comments/store.lua` 的 `serialize`）；ReviewRun / Finding 持久化定为 `<ws>/.pide/reviews.json`（与 `threads.json` / `comments.json` / `runs.json` 同一套 `Store:read_json` / `write_json` 约定），恢复规则必须定稿，否则重启后无法做正确的增量复审。**两条守卫（已核实现状）**：`review/init.lua:430` 的 `open_for_comment` 目前是 `if c.side ~= "base" and not cur_review then return nil, nil end`——`:PideReview` 已关闭时，对 ref↔ref 的 `side == "modified"`（带 `target_ref`）finding 按 `Enter` 会退回打开实时工作区文件，必须改为 `c.side == "base" or c.target_ref ~= nil` 时自动进入 review；`comments/relocate.lua:172-174` 只对 `side == "base"` 的固定 `base_ref` 跳过工作区漂移，`target_ref`（固定 commit SHA）必须同样跳过实时重定位。

### 授权与限制

- 允许重构阶段一代码，以项目整体架构合理性为前提；允许数据 schema 变更，不要求零迁移。
- 允许远端写操作（PR push / create），但由 pide 侧显式授权，不由 agent 自行执行。
- 除新增 `<leader>ap` 外不新增 leader 键；其余入口用 buffer-local 键、Dock 键、`⋯` 菜单与 Ex 命令。
- 阶段一测试与 `tests/arch_guard.lua` 必须保持全绿；`make check`（luacheck + stylua）与 `make test` 必须通过；windows-latest CI 保持必需。
- 实施阶段可以修改仓库代码与 git 状态；本文件是设计决定的唯一权威，确需偏离时先回写本文件再改代码。

## 背景与现状

阶段一已实现（约 19k 行）：Workspace（Default/Managed、`.pide/` 原子存储、单写锁、buffer guard）、双 Buffer Thread、`[C-<id>]` 评论（file/diff、Dock、浮窗、分批投递、重定位、Resolved/Reopen/Dismissed）、`:PideReview` 未提交 diff、当前节点 Fork、Handoff Merge 三步向导、leader 键边界。

集成点（file:line）：

| 领域 | 关键入口 |
| --- | --- |
| 传输 | `agent.spawn(opts)` `lua/pide/thread/transport_pi.lua:325`（**将下沉为 `lua/pide/transport_pi.lua`**，见 D24）；client 方法 `is_alive:132 / request:139 / call_sync:168 / get_state:196 / get_entries:210 / prompt:229 / steer:235 / follow_up:241 / abort:246 / clear_queue:251 / compact:256 / set_model:275 / set_thinking_level:281 / get_available_models:287 / fork(entry_id, cb):293 / stop:311`；**无 `notify` / `clone` / `get_tree` / `get_session_stats` / `get_available_thinking_levels` / `get_commands`**；client 只有单回调字段（`:337`）、单一事件分发点（`:110`）；模块只 require `pide.config` 与 `pide.process`（`:2-3`） |
| 运行时 | `Runtime:attach_client` `runtime.lua:351`（**直接覆盖 client 的三个回调**，赋值 `:354`）、`ensure_client:375`（`session_dir = <ws>/.pide/sessions`，`:392`）、`set_status:89`（idle/running/unread/failed/interrupted/needs_input）、`handle_event:274`、`abort:467`；`thread/init.lua:449` 的 `restore_workspace` 与邻近 reconcile 路径会 `rt:ensure_client()` 拉起 Pi 进程（重启恢复必须避免复活未完成 run）；**空闲 thread 保持 Pi 进程存活**；无 thread 级 `stop_all`（只有 `agent.stop_all` `transport_pi.lua:402`，已挂 `VimLeavePre:11`） |
| 进程 | `lua/pide/process.lua:161` `detach = not is_windows()`（POSIX detached，注释说明是为了让 Pi 在 Neovim 崩溃后存活）；Windows 下 detached 子进程会逃出 libuv Job Object |
| 一次性调用 | `run_ephemeral` `runtime.lua:693`：**无 session、无工具**，不可作为子代理 run 底座 |
| 存储 | `Store:read_json:138`、`write_json:146`（原子 + fsync）、`write_json_debounced:166`、`peek_json:304`；只读判定 `workspace.is_read_only` `workspace/init.lua:482`；`create_managed` `workspace/init.lua:302`（source_root/name/branch/base_ref/worktree_base/path/silent/initial_prompt）；`SUBDIRS = { artifacts, plans, sessions }` `workspace/storage.lua:10` |
| Thread 记录 | `thread/store.lua:30-60`：`parent_id` / `parent_ids` / `fork_entry_id` / `entry_lineage` / `origin` / `strategy` / `source_refs` / `included_summary` / `target_workspace_id` / `handoff_context` / `plan` / `backend_session_id` / `session_file` / `leaf_entry_id` / `queue{steering,follow_up,system}`；**无 `run_id`** |
| 队列 | `thread/queue.lua`：`enqueue:48`（仅 `steering`/`follow_up`）、`has_dedupe_key:30`（只扫这两条 lane）、`remove_item:67`（拒绝其他 lane）、`drain_user_queues:104`（**保留 `queue.system`**）；**system lane 无写入 API** |
| 评论投递 | `send_comments` `comments/dispatch.lua:284`；`resolve_target_thread:112-125`（**拒绝跨 workspace 目标**，报错 `:123`，新建 thread 只能在评论所在 workspace）；`format_batch_prompt` `protocol.lua:100`；`parse_comment_replies:229`（**只接受本轮预期 ID**）；`handle_turn_complete:175`；回滚 `handle_comment_rollback:221` → `state.rollback_dispatch:536`；Dock 目标三模式 `dock.lua:229-265` |
| 评论状态 | `create_comment` `comments/state.lua:323`（可编程创建，但首条消息硬编码 `role = "user"`、`persisted = "draft"`、`confirmation = nil`）；`is_sendable:301`（`sent` 只看 `draft_follow_up`）；`mark_sent:583`（follow-up 分支追加 `messages`）；`rollback_dispatch:536`（follow_up 分支 `:551` 起在 `#messages > 1 and last.role == "user"` 时弹出追加消息）；`VALID_SOURCE_TYPES` 含 `plan`（`:85`）、`VALID_ROLES` 含 `agent`（`:88`）、`confirmation` 取值 `"pending"`/`"resolved"`（`:31`）；字段表 `:16` 起**无 `target_ref` / `review_run_id` / `origin` / 证据字段**；`capture_source` 的 `hash` 是**片段** sha256（`comments/store.lua:95`），不是整篇文档 hash |
| Review | `discover_changes` `review/diff.lua:79-100`：始终比较 `base_ref`→worktree 并含未跟踪文件；`opts.base_ref` 已支持任意 commit-ish（`workspace/source.lua:148`），`review/session.lua:1009` 会传入 session 的 base_ref，但入口 `:PideReview`（`review/init.lua:250`）只用默认 HEAD；**不支持 ref↔ref**；`open_modified_buf:214` 读真实工作区文件；`comments/store.lua:57` 的 modified 侧优先 dirty buffer / 磁盘、base 侧用 `git show base_ref:path` |
| Merge | `validate_sources:98`（按 `thread_id` 去重）、`plan_target:163`、`prepare_preview:361`、`merge_threads:422`；向导 `STEPS` `wizard.lua:450`、`ACTION_KEYS:495`、`selected_source_ids:38`、`row_to_thread:131`；handoff 硬编码 `core.lua:467,472`、`wizard_format.lua:6,170,199`、`format.lua:169,195` |
| UI 原语 | `panel.register:133 / open:188 / close:163 / toggle:267 / current:151 / on_toggle:278`、`bind_buf_keys:65`、`create_scratch_buf:25`；已注册 kind：nav（左导航，仅 Threads）、shelf（`ui/nav.lua:204`，`botright` split + `winfixheight`，URI `pide://queue/<tab>`，winbar ` Queue Shelf `）、comments；Thread Tree `build_tree_lines` `ui/thread_tree.lua:264`（节点键 `thread:<id>` / `history:<id>:<idx>`，`MAX_HISTORY_ENTRIES = 20`，`s` 未绑 `:383`，**历史节点只对活跃 thread 展开** `:246`）；`menus.open_more_menu` `menus.lua:132`（条目表硬编码 `:135-144`，**无 `s` 拆分 skill 项**，`register_action:13` 只提供 handler 不加行） |
| 组合根 | `lua/pide/init.lua`（110 行）：`ensure_registered:55`，注册顺序 `workspace → thread → ui → comments → review → merge → menus → keys`（`:61-82`），`register_module:13` 走 `lifecycle` runner |
| 体积 | `review/session.lua` 38.7 KB、`thread/runtime.lua` 761 行、`comments/state.lua` 1046 行、`merge/wizard.lua` 660 行、`merge/core.lua` 511 行——新增能力必须落到新子模块（见「新增子模块边界」），不得继续堆进这些文件 |
| 测试 | `tests/run.lua:6` 收集 smoke + `tests/test_*.lua`，每个在子 nvim 跑；现有文件：`test_agent / test_comment_dock / test_comments / test_keys_nav_floats / test_merge / test_perf_transcript / test_review_relocate / test_thread / test_thread_tree / test_thread_view / test_ui_list / test_util_paths / test_util_primitives / test_workspace`；`tests/mock_pi.py` 已实现 get_state/get_entries/prompt/steer/follow_up/abort/clear_queue/compact/set_model/set_thinking_level，**未实现 fork/clone/get_tree/get_session_stats/get_available_thinking_levels/get_commands**；脚本前缀 `SPAWN_CHILD:/HANG:/HOLD:/NEEDS_INPUT:/ERROR:/BASH:/TOOL:/EDIT:/SPLIT:` |
| 守卫 | `tests/arch_guard.lua`（649 行）：`DOMAINS:4`、`DOMAIN_RANK:25`（现 `thread=11, ui=20, comments=21, review=30, merge=30, L4=40`）、`KNOWN_MODULES:40`、`DOMAIN_SET:66`、`classify_module:96`（内部模块判定 = 模块名匹配 `pide.<domain>.<sub>` 且该 domain 同时在 `DOMAINS` 与 `DOMAIN_RANK` 中；`KNOWN_MODULES` 为精确匹配且 `is_internal = false`）、`check_cross_domain_ref:384`（`src.rank <= dst.rank` 即违规，同 rank 互不可引；**Rule 2 在 `:413` 对 L4 同样生效**——组合根也不能 require closed 域内部模块）、`check_intra_domain_ref:430`（无条件记录域内边供环检测）、`check_snapshot:505`（closed 检查 `:516`）、自测 `run_self_tests:547`；white-box 白名单含 `tests/test_agent.lua → pide.thread.transport_pi`（下沉后移除）。**Rule 4b（域内边白名单 `ALLOWED_INTRA_EDGES`）已删除**：新增子模块不再需要登记域内边，环检测（Rule 4a）保留 |

已知偏差（实施时修正）：

- `lua/pide/keys.lua` 头部注释写「9-entry」，`M.LEADER_ITEMS` 实际 10 项（a,c,s,S,r,l,q,t,m,M）；`doc/ui.html:684` 同样写「9 项」但已列出这 10 个键（`s`/`S` 被算作一项）。新增 `p` 后实际 11 项（按 `s`/`S` 合并口径为 10 项），修订 PRD 14.6 与 `doc/ui.html:684` 时沿用同一口径。
- `doc/ui.html` 仍把 Merge 的 ACP backend 标为 Phase 2（`:744`、`:2520`）；Shelf 被固定为 Queue（`:722`、`:2822` `state.shelfTab = "queue"`），新增 Background 页需同步修订。
- 阶段一**没有任何附件实现**（全仓无 `images`/`attachment`），queue 项只有 `refs`。

## 全局不变量

1. 同一 run 内只有一个编排器；同一 client 只有一个命令写入方。
2. 主 thread 进程保持用户原样配置（不 `--no-extensions`、不 `--no-skills`、不注入 pide 自有 extension）。
3. 已发送的评论消息不可修改；Resolved 评论不再随后续问答发送；reviewer finding 复用既有 `sent` + `pending` 状态参与追问与返工，**不新增评论状态、不按 `origin` 排除 `is_sendable`**。
4. Merge 只组织上下文，不合并或移动来源代码；源 thread 历史不变；公共前缀只继承或引用一次；一个新 session 只能物理 fork 自一个谱系组。
5. 隐藏面板不终止 thread、子代理或后台命令；正常退出不终止 POSIX detached 文件重定向后台命令（B3-6），亦不由 `VimLeavePre` 对活跃 RPC 子代理静默发 `stop()`；退出前先落盘并明确告知仍在运行的任务（RPC 退出限制与只读恢复见 D31、B0-4）。
6. 不覆盖带未保存修改的编辑窗口；插件窗口启用 `winfixbuf`。
7. 写入 `.pide/` 前必须检查 `workspace.is_read_only`；只读 workspace 拒绝写入。
8. 不自动 `git add -A`；无法证明改动归属（含未知写集合）时拒绝自动提交。
9. **subagents / background 不得 require `pide.thread` 或其内部模块；`queue.system` 只能由 thread 域写入；thread 可以依赖 subagents 与 background。**
10. 子代理即关联子 Thread（PRD §9.2）：每个 run 都有对应子 thread 记录与完整 transcript，不存在与 thread 平行且不可见的第二套会话。
11. 遗留进程不得被静默接管或静默终止：重启必须对账并显式标注（失联运行中 / 已终止 / 只读未完成）。

## 批零（B0）：前置工作（阻塞后续批次）

**B0-1 transport 下沉与事件分发**（阻塞 B1-1 与 B2）：把 `lua/pide/thread/transport_pi.lua` 下沉为 L0 `lua/pide/transport_pi.lua`；同步 `tests/arch_guard.lua` 的 `KNOWN_MODULES`（增 `pide.transport_pi = entry("L0", "transport")`）、移除 `tests/test_agent.lua` 的白盒豁免、更新所有 require 路径与 AGENTS.md 架构说明；client 增加多播订阅（`subscribe(fn) → unsubscribe`），`Runtime:attach_client` 改为订阅而非覆盖；定义 run 活跃期间的唯一命令写入方（thread 域门控）与用户侧发送的路由/拒绝规则；建立 `run_id ↔ thread_id ↔ client` 绑定表（thread 域维护）；给 `agent.spawn` 增加 `leave_policy = "stop" | "detach"` 并改造 `transport_pi.lua:12-24` 的 `PideAgentLeave`（当前在 `VimLeavePre` 无条件 `M.stop_all()`），使 `VimLeavePre` 不对 detached run 显式调用 `stop()`（退出行为与恢复约束见 D31、B0-4）。验收：守卫与 `make check` / `make test` 全绿；新增测试覆盖「同时更新 transcript、统计预算、停止 run」的并发场景、run 结束后 client 归属切换，以及 `leave_policy = "detach"` 时 `VimLeavePre` 不显式调用 `stop()`。

**B0-2 system 投递协议 spike**（已完成）：已基于真实 Pi 1.8.0 定稿 `queue.system` 投递协议、状态行为、崩溃对账与共用载荷规范，详见 `### B0-2 system 投递协议`；后续由 B2-3 实现。

**B0-3 跨 Workspace fan-out 语义**（阻塞 B2）：定义评论所属 source workspace、子代理执行 workspace、回复回写 workspace 三者的关系，以及文件相对路径、base_ref 与锚点映射规则；处理「Managed worktree 以 HEAD 创建、源工作区未提交修改与未保存 buffer 不会带过去」——对 uncommitted Diff 评论的 worktree 隔离必须显式选择：在执行 workspace 重放未提交改动（patch apply）、或对这类评论禁用 worktree 隔离并说明原因；**定义修改落地后的审查闭环**（回复回写源 workspace 后，用户在源 Dock 看到的是旧代码，必须提示并可跳转到执行 worktree 或子 thread）。验收：语义表、映射规则与审查闭环写入本文件，并有对应单测。

**B0-4 Pi 能力面统一 spike**（已完成，结论见文末「B0-4 Pi 能力面统一 spike 结论」；阻塞 B1-1/B1-3/B1-7/B2-1/B2-6/B2-8/B3-0）：用真实 Pi 1.8.0 验证行为契约——`clone` 后进程是否切到新 session、`fork{entryId}` 是否产生独立 session 文件且源文件逐字节不变、entry 的 `id`/`parentId` 结构、`get_tree`/`get_entries` 返回形态、`get_session_stats` 字段（含是否能取到可用于 delta 的基线）、`get_commands` 能否检测 pi-subagents、`get_available_thinking_levels` 是否含 `max`、prompt `images[]` 的编码与大小限制、`--exclude-tools` / `-ne` + `-e` 的实际隔离效果、**stdio 断开后 Pi 是否继续工作并写 session 文件**（崩溃恢复前提）、**结构化 plan patch 的输出可靠性**（D18）、**`extension_ui_request` / `extension_ui_response` 的请求与应答协议**（D14 的 worker 自治边界需要自动应答）。**存在性已核实（见 D29），本 spike 只验行为契约**。验收：每项给出「可用 / 需退路 / Pi 侧缺口」结论；历史 Fork 的三条硬指标（子 session 独立、源 session 不变、子 thread 可独立继续对话且 lineage 记到 entry_id）在此一并判定。

## 批次一（B1）

**B1-0 rank 重排**：改 `tests/arch_guard.lua` 的 `DOMAIN_RANK` 为 D2 的值（`subagents`、`background`、`pr` 暂不写入 `DOMAINS`，避免 closed 检查要求 `init.lua`）；同步 `run_self_tests` 里写死的 rank 断言。验收：`make test` 与 `make check` 全绿，守卫自测通过。

**B1-1 transport 方法补齐**（依赖 B0-1 与 B0-4）：在 L0 `transport_pi.lua` 增加请求-响应方法 `clone`（后接 `get_state`）、`get_tree`、`get_session_stats`、`get_available_thinking_levels`、`get_commands`（沿用 `call_sync` / `request` 现有模式），以及**无回执单向 stdin 写入方法** `extension_ui_response` 与单向 `notify`（直接写 stdin JSONL，不注册 `_pending`、不等待 RPC `type="response"`，见 B0-4 结论）；**不重复实现事件订阅**（已在 B0-1 落地）。`extension_ui_response` 是 B2-7 worker 自治边界的底层依赖——现状 `runtime.lua:312` 已通过 `INTERACTIVE_UI_METHODS` 过滤阻塞对话框并置 `needs_input`（保持该过滤），但 transport 尚无应答方法。验收：`tests/test_agent.lua` 覆盖新方法；mock 补对应分支。

**B1-2 历史节点 Fork spike**：**已并入 B0-4**，保留编号以免引用漂移。

**B1-3 历史节点 Fork 实现**（依赖 B0-4）：按 B0-4 结论采用离线 JSONL 截断方案实现（三条硬指标已满足，无需下调验收）；Thread Tree `f` 改为「从光标所在节点 fork」（`ui/thread_tree.lua` 的 `bind_tree_keys`），并**支持展开非活跃 thread 的历史节点**（当前 `thread_tree.lua:246` 只对 active thread 展开），以便从另一 thread 的指定分支/历史节点派生；子 thread 记 `parent_id` + `fork_entry_id` + `entry_lineage`，源 leaf 与 session 文件不变。验收：`tests/test_thread.lua` 新增用例覆盖历史节点 fork、非活跃 thread 历史展开与源不变。

**B1-4 Common-prefix 与混合来源 Merge**（依赖 D33、B0-4 与 B1-3）：新增 session JSONL 离线解析器，**直接读取各来源 thread 记录的 `session_file`**（子会话与 thread session 同级，见 D7），按 entry `id`/`parentId` 求最长公共前缀并提取后缀，`get_tree` 仅用于 label 与校验；引入 `MergeSourceRef`（thread_id、session_file、branch_leaf_entry_id、cutoff_entry_id、attachments）替换现有按 `thread_id` 的来源身份（`merge/core.lua:98`、`wizard.lua:38,131`）；按 D12/D33 明确 primary lineage 与其余谱系组的落地方式，并写入 `parent_ids`/`parent_id`/`fork_entry_id`/`entry_lineage`/`source_refs`/`handoff_context`；向导第 1 步支持展开/勾选 branch、截断节点与附加材料，第 2 步增「来源关系」分组区与 Comparison First 对比视图，第 3 步摘要三段化；新 thread 记录来源链接、策略与落地方式、纳入与排除内容、未解决冲突与假设、证据路径、target workspace 与 backend/模型/thinking；去掉 `core.lua:467,472`、`wizard_format.lua:6,170,199`、`format.lua:169,195` 的 handoff 硬编码；附加材料中的 plans 先按现有 `thread.plan` 与 `.pide/plans/` 文件读取，B3-0/B3-1 落地后再兼容新 plan 结构。验收：`tests/test_merge.lua` 覆盖公共前缀只继承一次、落地方式记录、多谱系组 primary/其余组处理、冲突呈现、纳入/排除记录、源历史不变、跨 Project 仍被拒绝。

**B1-5 用量展示**：`get_session_stats` 接入；composer winbar 模型段旁显示 ctx% 与 cost，turn 结束与 compact 后刷新，不轮询，≥85% 高亮；thinking 列表改用 `get_available_thinking_levels`（含 `max`）。验收：`tests/test_thread_view.lua` 或新用例覆盖 winbar 文案与刷新时机。

**B1-6 文档修正**：`doc/ui.html` 去掉 ACP backend 的 Phase 2 标注（`:744`、`:2520`）；`keys.lua` 头部注释与实际条目数对齐；PRD 14.6 与 `doc/ui.html:684` 的键位边界在 B3-1 引入 `p` 时一并修订。验收：文档与实现一致。

**B1-7 prompt 附件（images[]）**（依赖 B0-4）：按 D30 实现选图入口、编码、transcript 展示、排队项携带、撤回回填（PRD §5.2 要求撤回时保留附件与引用）、持久化与 mock。验收：单测覆盖附件随 prompt 发送、随队列项撤回回填、持久化往返；降级按 D30 处理。

## 批次二（B2）

**B2-0 域骨架与共享基础设施**：新建 `lua/pide/subagents/init.lua`（rank 15）与 `lua/pide/background/init.lua`（rank 12）门面；`arch_guard` 注册两个域的 `DOMAINS`、`DOMAIN_RANK`、`KNOWN_MODULES`；`lua/pide/init.lua:55` 的 `ensure_registered()` 按 D28 顺序注册（background 骨架必须早于 B3-3/B3-5 的只读查询）；background 骨架至少提供 `active_tasks(ws_id)` 只读查询；`config.lua` 增 `subagents` 配置段（`provider`、`max_depth`、`max_concurrency`、`max_spawns_per_thread`、预算阈值 `max_turns` / `max_wall_ms` / `max_tokens` / `max_cost_usd` 与默认值、`budget_summary_timeout_ms`）与 `background` 配置段；**`menus.lua` 改为可注册项列表**（`register_action` 扩展为带分组与可见性条件的注册表），供 B2-7/B2-8/B3-4/B3-5 复用，避免散落修改硬编码 items。验收：守卫通过，两个域内无 thread/comments 依赖，配置字段与菜单注册有单测。

**B2-1 native provider**（依赖 B0-1/B0-4）：用 L0 `pide.transport_pi` 的 `agent.spawn` 创建子 run，自带 session 与工具（不能用 `run_ephemeral`）；按 B0-4 结论默认传 `-ne`（按配置叠加显式 `-e` 白名单与 `--tools`/`--exclude-tools`）；子会话按 D7 与 thread session 同级存放；spawn 后立即记录 `get_session_stats` 基线（D5）。验收：单测覆盖 spawn/stop、目录布局、隔离参数与基线记录。

**B2-2 run 状态机与预算监管**：实现 D5 的状态集合（含 `budget_summarizing`）与 delta 计量（turn 计数、wall-clock、`get_session_stats` 阈值减基线），触顶先内部 Steer 总结，总结超时或总结 turn 再次调用工具时最终 abort，结果标 `partial` 并记录原因。验收：单测覆盖各阈值触顶路径、delta 计量、`partial` 与总结超时路径。

**B2-3 结果回传**（按 D6）：subagents 发 `run_result` 事件；thread 域订阅并调用新增的 `enqueue_system(thread_id, payload)` 写 `queue.system`，按 `### B0-2 system 投递协议` 实现入队去重、出站折叠、消费确认、用户队列隔离与崩溃对账（模块落位见「新增子模块边界」的 `thread/system_delivery.lua` 与 `queue.lua`，`runtime.lua` 仅保留薄生命周期钩子）。验收：单测覆盖事件→写入链路、投递时机、去重、`Clear queue` 不影响 system、`needs_input` 恢复/覆写与崩溃窗口。

**B2-4 持久化与恢复**（按 D31/D32）：`runs.json` 读写（`Store:read_json` / `write_json` / `write_json_debounced`），记录 `source_workspace_id` / `execution_workspace_id` / `parent_thread_id` / pid / pgid / host / 启动标识；父 workspace 写索引条目；按 D32 顺序写入并对账，重启恢复与残留进程标注按 D31 执行；只读 workspace 拒绝写入。验收：单测覆盖重启恢复、双记录对账、只读拒绝，**外加真实崩溃恢复测试**（真实起进程、杀掉宿主、重启对账）。

**B2-5 硬限制与停止**：`max_depth` / `max_concurrency` / `max_spawns_per_thread` 生效；停止单个 run 与 `subagents.stop_all()`；**停止入口放在左导航 Threads、Thread Buffer 与 Thread Tree 的本地键**（PRD §14.3 规定 Comment Dock 只承载评论列表、§9.2 要求子代理在 Thread 视图可查看与停止）；正常退出前落盘并明确告知仍在运行的 run（退出与恢复语义见 D31、B0-4）。验收：单测覆盖上限、停止与退出告知。

**B2-6 pi-subagents 检测与标注**（依赖 B0-4）：按 B0-4 结论采用三层检测（`get_commands` + 静态配置 `pi list`/`settings.json` + 运行时工具层 `toolsAdded`/`tool_execution_start`），在 `health.lua` 与 Thread 视图标注；主 thread 内 agent 调用 `subagent` 工具时标为「外部委派」，不纳入谱系与 `queue.system`；命名约束写入 provider 文档与测试注释。验收：单测覆盖三层检测与标注。

**B2-7 统一创建流程与入口**：实现 D14 的统一「创建子代理任务」流程与配置浮窗（落在 ui 域）；交付**核心流程 + 当时已具备数据模型的来源 adapter**：评论批次（合并为一个任务 / 逐条 fan-out）、Thread Buffer `s` 拆分 skill、`⋯` 菜单 `s` 拆分 skill 派生子 Thread、Thread Tree 历史节点 `s`（含非活跃 thread 历史节点，见 B1-3）、另一个 thread 或其指定分支、merge 后上下文；**review item adapter 随 B2-8、plan item adapter 随 B3-0 交付**；worker 自治边界按 D14 实现（可逆自决、不弹窗阻塞、不可逆高危才停下确认，`extension_ui_request` 需自动应答策略）；跨 workspace 语义与审查闭环按 B0-3 执行；逐条 fan-out 时每条评论一个独立子 thread，各自回写自己的评论；每个 run 按 D27 adopt 为子 thread。验收：`tests/test_comment_dock.lua` 覆盖两类评论目标与逐条 fan-out，另有用例覆盖 Tree/Thread/⋯ 菜单入口、worker 自治与跨 workspace 映射。

**B2-8 reviewer**（依赖 B0-4）：单个 run，instructions 含 Standards 与 Spec 两轴；Spec 轴缺「原始要求」来源时拒绝发起；**ReviewRun 与 Finding 数据结构**（审查 base/head、workspace、原始要求来源、证据、锚点、初始快照、修订基线、`review_run_id`）与持久化/恢复规则按 D34 定稿；**扩展 diff 范围**：`review/diff.lua` 支持 PRD §7.1 的 uncommitted / branch / commit / merge-base / 指定 ref（含 ref↔ref），ref↔ref 时 Base 与 Modified 都从 git blob 加载只读 buffer（当前 `open_modified_buf:214` 读真实工作区），评论补 `target_ref` / `head_ref` / `review_run_id` / `origin` / 证据 / revision 并加入序列化，并按 D34 补 `open_for_comment`（`review/init.lua:430`）与 `relocate`（`comments/relocate.lua:172-174`）两条守卫；**定义用户触发入口**（Ex 命令 + `⋯` 菜单，不新增 leader 键）；reviewer 结构化输出由 pide 解析后按 D15 落评论（`persisted = "sent"`、`confirmation = "pending"`、首条 `role = "agent"`、`origin = "reviewer"`、`draft_follow_up = nil`）；finding 必须附证据；交付 review item 的子代理入口 adapter。验收：单测覆盖 findings 落评论、无证据不进列表、Spec 轴缺来源被拒、审查范围选择、ref↔ref 锚点正确、finding 追问与撤回保留原文、重启后 ReviewRun 可恢复。

**B2-9 修复循环**：返工走 Follow-up 或新子 thread；新增修订范围由 ReviewRun 记录决定，含未提交变更的情形（不能只存 baseline commit，否则 baseline..worktree 会同时包含原变更与修复）；**blast radius 按 D16 口径**（改动文件集合 + 文本 grep 命中 + finding citations，不做调用图，不 require `pide.ui.citations`）；只把增量交给 reviewer 复审。验收：单测覆盖返工路由、增量范围与未提交场景；补「发起审查 → Dock 落 finding → 返工 → 增量复审」的端到端验收。

**B2-10 workspace 选择**：默认独立 worktree（`create_managed`，base ref 取当前 HEAD），当前 workspace 仅显式选择时使用并附共享文件风险提示；逐条 fan-out 时每 run 一个 worktree，run 记录 `execution_workspace_id` 与 `source_workspace_id`；未提交改动的可见性按 B0-3 处理。验收：单测覆盖两种选择、记录字段与未提交场景。

## 批次三（B3）

**B3-0 Plans 数据模型与 UI**：扩展 `thread.plan`（Group/Item、blocking edges、loose items、`in_progress` 与 `delegated` 区分）；按 D18 实现结构化 plan patch 通道（schema 校验、blocking edges 校验、`expected_revision` CAS、冲突拒绝）、可编辑视图（主区域只读渲染 + buffer-local 键，不新增 leader 键）与并发编辑规则；交付 plan item 的子代理入口 adapter。验收：单测覆盖模型约束、patch 校验与 CAS 冲突、编辑操作、delegated 项与并行步骤。

**B3-1 plan doc 与 Plan 评论**：plan doc 触发按 D18（规划 turn 结束且 plan 有变更时写 `<ws>/.pide/plans/`）；`<leader>ap`（`keys.lua:20` 的 `LEADER_ITEMS` 增 `p`）与 `:PidePlanReview`（`plugin/pide.lua`）加载到主工作区；`<leader>ac` 留评论，走 comments 全链路。**Plan 评论元数据需补齐**：`workspace/init.lua:574-576` 的 `resolve_buffer_context` 对普通文件 buffer 只返回 `file`/`diff`，plan doc 加载入口必须显式标 `source_type = "plan"`（`VALID_SOURCE_TYPES` 已含 `plan`）；`comments/store.lua:95` 的 `hash` 是片段 sha256，需**新增 plan doc 内容 hash 字段**（PRD §6.2/§16.2 要求 Plan 保存文档路径与内容 hash）；重定位沿用 quote/hash；plan doc 更新时保留旧评论快照与修订历史。验收：单测覆盖 plan doc 生成与加载、Plan 评论锚定与内容 hash、doc 更新后的评论重定位。

**B3-2 步骤执行记录与 Nudge**：步骤记录含状态与负责人、工作说明与完成条件、实现摘要、验证命令与结果、commit subject、相关 files/specs/changes/commits、review 状态；重开步骤产生新修订记录不改写旧历史；Nudge 按 thread 状态分流。验收：单测覆盖记录字段与 Nudge 分流。

**B3-3 分步提交**：baseline 记录、delta 计算、归属证明按 D19（独占检查覆盖 background + subagents + 同 workspace 其他活跃 thread + 用户编辑与外部进程变化；未知写集合 fail closed）、`plans.auto_commit` 开关；无法证明归属时拒绝自动提交并说明原因，禁止 `git add -A`；计划完成后产出 PR 用的 Summary / Changes / Testing。验收：单测覆盖归属证明各条、未知写集合拒绝路径与并发 run 拒绝路径。

**B3-4 基础 PR 创建**：`gh` CLI 编排——preflight（已提交、工作区状态、base 同步与冲突）→ 完整 diff 审查与最终 tree 验证（**依赖 B2-8 的 ref↔ref diff 能力**）→ 按仓库 PR 模板与真实证据合成 title 与 body（Summary / Changes / Testing / Merge Danger / UI 媒体）→ **body 预览与编辑浮窗**（UI 媒体从 workspace 内图片文件选择，不引入图床）→ pide 侧显式授权后 push → `gh pr create --draft|--ready`，失败给 compare URL；不引入 token 管理，不让 agent 自行 push；**入口**为 Ex 命令 + `⋯` 菜单（不新增 leader 键），**由 L4 侧（`plugin/pide.lua`、`menus.lua`）注册并调用 `pide.pr` 门面**；模块为 rank 50 封闭域 `lua/pide/pr/`（`init.lua` 门面 + preflight / body / preview / gh），在 `arch_guard` 登记 `DOMAINS`、`DOMAIN_RANK.pr = 50`、`KNOWN_MODULES` 门面条目（见 D28）。验收：单测覆盖未推送分支、base 冲突、dirty tree、`gh` 失败、compare URL 兜底与 body 结构（用 mock `gh`）；守卫与 `make test` 全绿。

**B3-5 Workspace 生命周期与上下文交接**：External 接管（不移动/重命名/回收）、rename / archive / restore、状态展示（branch、base、ahead/behind、未提交变更）；从已有或合并 thread 创建 Managed worktree，携带 handoff 摘要与来源链接、当前 plan/task-spec、相关 comments、未解决冲突、假设与完成条件，新 worktree 中创建执行 thread，原 thread 作为设计来源保持不变；归档前展示仍在运行的 thread、子代理与后台命令（依赖 B2-0 的 background 只读查询）；**PRD §4.3「Agent 请求在 side workspace 执行、用户授权后创建并启动新 thread」纳入本任务**；**UI 入口按 D22**（tabline + Ex 命令 + Thread 上下文菜单，不放左导航、不新增 leader 键）。验收：`tests/test_workspace.lua` 扩展覆盖接管规则、上下文交接内容、归档前展示与归档恢复。

**B3-6 后台命令完整能力**（骨架已在 B2-0）：在 `lua/pide/process.lua` 之上实现 start/list/output/stop、有界日志与退出状态、按任务 id 精确停止、宿主退出清理策略（按 D31：正常退出不终止 detached 进程，落盘并告知；**stdout/stderr 必须重定向到有界日志文件而非管道**，否则宿主退出后进程会因 EPIPE 退出；`process.lua` 现状只支持管道与函数回调，需扩展文件重定向，必要时改用 `uv.spawn` + 文件 fd）；持久化位置定为 `<ws>/.pide/background.json`（与 `threads.json` / `runs.json` 同一套 `Store:read_json` / `write_json` 约定），重启恢复语义在此定稿；结果摘要按 D6 通道（background 事件 → thread 域写 `queue.system`）回传；底部 `shelf` 面板新增 Background 页并定义 Queue ⇄ Background 切页（`ui/nav.lua:204` 现为单页 `pide://queue/<tab>`）；按 PRD §9.2 把启动原因、运行状态、退出码与日志链接记录在发起 thread 的消息流 / `queue.system` / Shelf 页；同步修订 PRD §14.3 与 `doc/ui.html:722,2822`。验收：`tests/test_background.lua` 覆盖启停、日志边界、精确停止、重启恢复与 Shelf 切页。

## 新增子模块边界

现有大文件（`review/session.lua` 38.7 KB、`thread/runtime.lua` 761 行、`comments/state.lua` 1046 行、`merge/wizard.lua` 660 行）不得继续吸收阶段二能力。新增能力按下列子模块落位。守卫只要求：模块路径可被 `classify_module` 解析、不引入域内环（Rule 4a）、不 require 自己的域门面；域内边白名单（Rule 4b）已删除，新增子模块无需登记域内边：

| 域 | 新增子模块 | 职责 |
| --- | --- | --- |
| L0 | `lua/pide/transport_pi.lua` | 从 `thread/` 下沉的 Pi RPC 传输与 client（含多播订阅） |
| subagents | `init.lua` / `autonomy.lua` / `detect.lua` / `provider.lua` / `native.lua` / `workspace_select.lua` / `budget.lua` / `limits.lua` / `runs.lua` / `registry.lua` | 门面、非交互子代理自治策略与 `extension_ui_request` 分类/风险评估/自动应答、`pi-subagents` 三层检测与外部委派工具识别、provider 契约、native 实现、workspace 选择与 worktree 隔离、预算监管、D8 硬限制与并发 FIFO 排队、run 持久化与对账、活跃 run 注册表 |
| background | `init.lua` / `supervisor.lua` / `store.lua` / `logs.lua` | 门面、进程监管/精确启停/退出策略/重启对账与 `detached_running` 监控、`background.json` 原子持久化与关闭钩子、有界日志文件管理与读取 |
| thread | `attachments.lua` / `run_binding.lua` / `pi_subagents.lua` / `adopt.lua` / `ui_requests.lua` / `system_delivery.lua` / `usage.lua` / `plan.lua` / `plan_doc.lua` / `plan_steps.lua` / `plan_patch.lua` / `step_commit.lua` / `plan_pr_report.lua` | 图片附件 MIME 校验、base64 编码、Pi `images[]` 载荷构造与模型能力校验；`run_id ↔ thread_id ↔ client` 双向绑定表与单写入方命令门控、`pi-subagents` 线程侧观测/client 探测与离线状态汇总、run ⇄ 子 thread adopt、`extension_ui_request` 线程侧通知/对话分发与 `respond_ui` 应答处理（`runtime.lua` 仅保留单行调用钩子）、`queue.system` 信封构造/折叠/消费确认与崩溃对账（`queue.lua` 负责 lane 读写、去重、队列隔离与 `resync_client`；`runtime.lua` 仅保留薄生命周期钩子）、`get_session_stats` 用量归一化与按需刷新、plan 模型与校验、plan doc Markdown 生成/原子写入与修订历史追踪、步骤执行记录与 Nudge 状态分流、结构化 patch 应用与 CAS、分步提交基线快照/五源独占检查/归属证明、PR 计划报告聚合与 Markdown 格式化 |
| comments | `fanout.lua` / `subagent.lua` | 跨 workspace fan-out 三方映射、路径归一化、未提交隔离策略与审查闭环纯语义模块（经 `require("pide.comments").fanout` 暴露）；评论批次合并/逐条 fan-out 子代理派发、`run_result` 回复回写与跨 workspace 跳转（B2-7b） |
| review | `refs.lua` / `snapshot.lua` / `run_store.lua` / `run.lua` / `scope_ui.lua` / `subagent.lua` / `reviewer.lua` / `fix_loop.lua` | ref↔ref diff 与 blob 只读 buffer、临时 `GIT_INDEX_FILE` 快照提交、`reviews.json` 持久化与 schema 校验、ReviewRun / Finding 生命周期与派发追溯、范围参数解析与选择浮窗、review finding 子代理任务包与派发入口、单 run Standards+Spec reviewer 编排 / 结构化输出解析 / finding 落评论、B2-9 修复循环（Follow-up 或子代理返工路由、增量范围计算、D16 blast radius 与增量复审编排） |
| merge | `lineage.lua` / `sources.lua` / `execute.lua` / `wizard_sources.lua` / `wizard_compare.lua` / `handoff.lua` | session JSONL 谱系解析、`MergeSourceRef` 与谱系分组、Common-prefix 物理 fork 落地与结构化 `merge_record` 构建、向导第 1 步来源/分支/截断/附件选择、第 2/3 步 Comparison First 与冲突提取、Managed worktree 上下文交接与 side workspace 请求解析/fail-closed 授权 |
| pr | `init.lua` / `preflight.lua` / `body.lua` / `preview.lua` / `gh.lua` | PR 编排；rank 50 封闭域，门面 `pide.pr`（见 D28） |
| ui | `attachments.lua` / `subagent_create.lua` / `subagent_source.lua` / `shelf.lua` / `plan_view.lua` / `plan_dispatch.lua` | prompt 图片附件选择浮窗（B1-7）；统一「创建子代理任务」浮窗与来源上下文提取（供 comments / review / menus / tree / thread / plan 复用）；Queue ⇄ Background 双页 Shelf（从 `ui/nav.lua` 拆出，B3-6）；plan 可编辑视图（B3-0）与 Plan Review 文档加载入口（B3-1）；plan item 子代理任务包适配器与无阻塞步骤并行派发（B3-0d） |

## 跨域接口契约（schema 与 API）

本节是跨域调用的实现依据：任务包、持久化 schema、门面 API、system 投递、Ex 命令与键位。与任务描述冲突时以本节为准；标注「定稿：<任务>」的字段或机制由该任务确定后回写本节。

### 1. 任务包与上下文附件（B2-7；ui / comments / review / merge → subagents）

```lua
---@class PideContextAttachment
---@field kind "comment"|"plan"|"artifact"|"decision"|"thread_branch"
---@field id string|nil        -- comment id、plan item id 或 thread/branch/entry 标识
---@field path string|nil     -- workspace 相对路径（plan doc、artifact）
---@field revision string|nil -- plan revision、内容 hash 或 branch_leaf_id
---@field note string|nil

---@class PideTaskSourceRef
---@field thread_id string
---@field title string|nil
---@field ws_id string|nil
---@field origin string|nil
---@field branch_leaf_id string|nil
---@field entry_id string|nil
---@field is_merged boolean|nil
---@field strategy string|nil
---@field parent_ids string[]|nil
---@field lineage table[]|nil
---@field merge_summary string|nil
---@field unresolved_conflicts string[]|nil
---@field excerpt string|nil

---@class PideIsolationPolicy
---@field decision "use_worktree"|"use_current"|"disable_isolation"|nil
---@field isolation_allowed boolean|nil
---@field effective_mode "current"|"worktree"|nil
---@field reason_code string|nil
---@field reason string|nil
---@field blockers table[]|nil

---@class PideTaskPackage
---@field goal string
---@field completion string|nil
---@field role "worker"|"reviewer"
---@field instructions string|nil
---@field context_mode "fresh"|"fork"|"compact"
---@field fork_entry_id string|nil
---@field source_thread_id string|nil
---@field source_branch_leaf_id string|nil
---@field source_entry_id string|nil
---@field source_ref PideTaskSourceRef|nil
---@field comment_ids string[]
---@field comment_block string|nil
---@field attachments PideContextAttachment[]
---@field workspace { mode?: "current"|"worktree", ws_id?: string, base_ref?: string }
---@field isolation_policy PideIsolationPolicy|nil
---@field tools string[]|nil
---@field skills string[]|nil
---@field model string|nil
---@field thinking string|nil
---@field foreground boolean
---@field dedupe_key string|nil
```

- `MergeSourceRef.attachments[]`（D33）与 `PideTaskPackage.attachments[]` 共用 `PideContextAttachment`。
- `comment_block` 由现有 `comments/protocol.lua:100` 的 `format_batch_prompt` 产出，任务包不重新定义评论块格式。
- `workspace.mode` 默认 `"worktree"`；`task_package.isolation_policy` 与 `task_package.workspace.ws_id` 优先于 `opts.isolation_policy` / `opts.execution_workspace_id`。
- `context_mode == "fork"` 必须带 `fork_entry_id`；`foreground` 语义（定稿）：`foreground = true` 立即切换并打开 adopt 后的子 Thread 视图；`foreground = false`（默认）保持当前视图、结果经 `queue.system` 异步回传；二者均不阻塞 Neovim 事件循环。

### 2. subagents 门面（rank 15；不 require `pide.thread`）

```lua
subagents.spawn(task_package, opts)              -- opts: { parent_thread_id?, source_workspace_id?, execution_workspace_id?, provider?, isolation_policy?, dirty_files?, untracked_files?, uncommitted_files?, worktree_base?, silent? } → run|nil, err
subagents.spawn_fanout(task_packages, opts)      -- 逐条独立 spawn；mode == "worktree" 时剥离 execution_workspace_id / workspace.ws_id，每 run 分配独立 Managed worktree → run[]|nil, err|table[]|nil
subagents.get(run_id)                            -- → run|nil
subagents.set_child_thread_id(run_id, thread_id) -- → boolean, err（thread adopt 绑定或 D9 回滚写 nil）
subagents.mark_orphaned(run_id)                  -- → boolean, err（D9：父 thread 缺失时标记 run.orphaned = true）
subagents.list(ws_id)                            -- → run[]
subagents.active_runs(ws_id)                     -- → run[]（B3-3 独占检查）
subagents.status(run_id)                         -- → status|nil
subagents.steer(run_id, text)                    -- → boolean, err
subagents.interrupt(run_id)                      -- → boolean, err（可选能力）
subagents.respond_ui(run_id, reply)              -- → boolean, err（可选能力；对暂停等待确认的高危 `extension_ui_request` 发送显式应答并解除挂起）
subagents.classify_ui_request(req)               -- → { method, category = "notification"|"dialog"|"unknown", blocking, expects_response }
subagents.evaluate_ui_request(req)               -- → { method, category, action = "notification"|"auto_respond"|"confirm_required"|"ignore", blocking, high_risk, reply?, reason, risk_reason? }
subagents.is_high_risk_ui_request(req)           -- → boolean, reason|nil
subagents.stop(run_id, opts)                     -- opts?: { status?: "cancelled"|"failed", reason?: string } → boolean, err
subagents.stop_all(opts)                         -- → integer（停止数量）
subagents.resume(run_id)                         -- → run|nil, err（可选能力）
subagents.result(run_id)                         -- → { summary?: string, evidence: string[], partial?: boolean }|nil
subagents.capabilities()                         -- → table（provider 能力声明）
subagents.detect_pi_subagents(opts)              -- → PidePiSubagentsDetection（{ enabled, sources, details }；三层检测：静态配置/扩展、`pi list`、`get_commands`/session `toolsAdded`/运行期工具事件）
subagents.is_external_delegation_tool(tool_name) -- → boolean（匹配 `pi-subagents` 外部委派工具名）
subagents.RESERVED_EXTERNAL_TOOL_PATTERNS        -- string[]（保留外部工具命名模式：`subagent*`、`contact_supervisor`、`structured_output`、`bg_wait`，避让 D10 工具名冲突）
subagents.restore_workspace(ws)                  -- → run[], err；重启恢复与双记录对账（自动挂接 workspace.on_open）
subagents.mark_incomplete(run_id, reason?)       -- → ok, err；D32 单侧崩溃对账时将缺少 `child_thread_id` 的非活跃 run 标为 `failed`/`incomplete` 并落盘
subagents.flush(ws_id?)                          -- 同步落盘待写的 `runs-index.json`（退出/测试用）
subagents.probe_run_process(record)              -- → PideRunProcessProbe（校验 host + PID 存活 + 平台 start_token 防 PID 重用）
subagents.on_event(fn)                           -- → unsubscribe；fn(ev)
subagents.on_flush(fn)                           -- → unsubscribe；注册退出前落盘回调（在 `VimLeavePre` 发出退出告知前执行）
subagents.format_leave_notice(runs?)             -- → string|nil；格式化正常退出时仍在运行的 run 告知（含 `run_id`/`role`/`status`/`execution_workspace_id`/`session_file` 及 D31/B0-4 恢复说明）
```

- 未提供 `isolation_policy` 与显式阻塞列表（`dirty_files` / `untracked_files` / `uncommitted_files`）时，`worktree` 模式（含跨 workspace 指定 `execution_workspace_id` / `ws_id`）直接检查 `source_workspace` 的未保存 modified buffer、`git status --porcelain=v1 -uall`（忽略 `.pide/` 运行时元数据，但检查 `task_package.attachments` 引用的 `.pide/plans/*`、`.pide/artifacts/*` 及其他 workspace 本地文件），命中时 fail-closed 降级为 `current` 并附加共享文件风险约束；冲突的 `workspace.mode` 与执行 workspace 指定直接拒绝。
- 事件：`ev.type == "run_result"`，payload `{ run_id, parent_thread_id, status, summary, evidence = string[], dedupe_key, partial }`（D6）；状态迁移另发 `ev.type == "run_status"`，payload `{ run_id, status, reason? }`；自治与扩展 UI 事件另发 `run_notification`（只读通知，非阻塞）、`run_autonomous_decision`（非高危阻塞对话框按 B0-4 默认 fail-closed 回 `{ cancelled = true }` 并记入 `run.autonomous_decisions`）、`run_needs_confirmation`（不可逆高危操作暂停等待显式确认并写 `run.pending_ui_request`）与 `run_confirmation_resolved`。
- `run` 内存对象字段与 `runs.json` 记录同名（见 3）；门面不暴露 provider 内部句柄。
- 订阅约定与 `thread.on_event` 一致：`on_event(fn)` 返回幂等 unsubscribe（`util.lua:192-198`）。
- **硬限制与超 `max_concurrency` FIFO 排队策略（B2-5 定稿）**：
  - `max_depth`（默认 `2`）：按 `depth = parent_run and (parent_run.depth + 1) or opts.depth or 1` 计算；`depth > max_depth` 时拒绝 spawn 并返回 `max_depth_exceeded`。
  - `max_spawns_per_thread`（默认 `16`）：按 `parent_thread_id` 累计记录已接收的 spawn 次数（不因完成/取消递减）；达上限后拒绝并返回 `max_spawns_per_thread_exceeded`。
  - `max_concurrency`（默认 `4`）：统计全局执行中的 run（`running` / `budget_summarizing`）数量；已满时新 run 以 `status = "queued"` 入 FIFO 队列（立即发出 `run_status = "queued"`），待任一执行中 run 进入终态后自动按 FIFO 顺序提升启动；`stop(run_id)` / `stop_all(opts)` 可在启动前直接取消排队中的 run 并移出队列。
  - 正常退出（`VimLeavePre` / `PideSubagentsLeave`）：不调用 `stop()` 终止 `leave_policy = "detach"` 的运行中 client，先执行 `on_flush` 回调与可写 workspace store 的 `flush()` 落盘，再通过 `format_leave_notice()` 明确告知所有仍活跃的 run。

### 3. `runs.json` 与父 workspace 索引（B2-4；D31 / D32）

执行 workspace 的 `<ws>/.pide/runs.json`：

```lua
---@class PideRunsFile
---@field version integer
---@field runs table<string, PideRunRecord>

---@class PideWorkspaceResolution
---@field requested_mode "current"|"worktree"
---@field effective_mode "current"|"worktree"
---@field decision "use_worktree"|"use_current"|"disable_isolation"
---@field source_workspace_id string
---@field execution_workspace_id string
---@field created_worktree boolean
---@field base_ref string|nil
---@field downgraded boolean
---@field shared_file_warning boolean
---@field reason_code string|nil
---@field reason string|nil
---@field blockers table[]

---@class PideAutonomousDecision
---@field id string|nil
---@field method string
---@field title string
---@field response { value?: string, confirmed?: boolean, cancelled?: boolean }|nil
---@field reason string
---@field timestamp integer

---@class PideRunRecord
---@field run_id string
---@field provider "pide"|"pi-subagents"
---@field requested_provider string|nil
---@field fallback_notice string|nil
---@field role "worker"|"reviewer"
---@field status "queued"|"running"|"budget_summarizing"|"completed"|"failed"|"cancelled"|"budget_exhausted"
---@field partial boolean|nil
---@field orphaned boolean|nil            -- D9：父 thread 缺失未投递时置 true
---@field reason string|nil               -- budget_exhausted（partial=true）枚举："max_turns"|"max_wall_ms"|"max_tokens"|"max_cost_usd"|"summarize_timeout"|"summarize_steer_unconsumed"|"summarize_tool_call"；cancelled 为 "stopped"|"interrupted" 等；failed 为错误消息或重启对账 "incomplete_after_restart"
---@field recovered_state "incomplete"|"detached_running"|nil -- 重启对账标记："incomplete"（死进程只读历史）|"detached_running"（失联运行中，可查看 session_file 与精确停止）
---@field read_only boolean|nil           -- 重启恢复的历史/失联记录标记
---@field parent_thread_id string|nil
---@field child_thread_id string|nil      -- adopt 成功后写
---@field source_workspace_id string|nil
---@field source_workspace_root string|nil  -- 跨 workspace run 写入归一化 source root，避免重启后 session workspace.id 变化导致失配
---@field execution_workspace_id string|nil
---@field execution_workspace_root string|nil  -- 归一化执行 workspace root，与内存 run 对象 1:1 对应
---@field workspace_resolution PideWorkspaceResolution
---@field depth integer
---@field parent_run_id string|nil
---@field session_file string|nil
---@field pid integer|nil
---@field pgid integer|nil
---@field host string|nil
---@field start_token string|nil          -- 进程启动签名（B2-4 定稿）：Linux 为 "linux-proc-stat:<field22_starttime>"（/proc/<pid>/stat）；macOS/BSD 为 "posix-lstart:<LC_ALL=C ps -o lstart=>"；Windows 为 "win:<filetime>"（kernel32 GetProcessTimes / PowerShell StartTime.ToFileTimeUtc）；未取到 OS 时间戳时回退为 "spawn:<pid>:<uv.hrtime()>"（终止前 fail-closed，仅放行 OS token_match == true）
---@field budget { max_turns?: integer, max_wall_ms?: integer, max_tokens?: integer, max_cost_usd?: number, summary_timeout_ms?: integer, baseline?: { tokens_total: integer, cost: number, assistant_messages: integer } }
---@field dedupe_key string|nil
---@field autonomous_decisions PideAutonomousDecision[]|nil -- 非交互子代理对非高危阻塞对话框的 fail-closed 自动应答记录（默认 { cancelled = true }）
---@field pending_ui_request table|nil                      -- 高危/不可逆确认暂停时保存的挂起 extension_ui_request；应答或终态时清空
---@field result { summary?: string, evidence?: string[] }|nil
---@field created_at integer
---@field updated_at integer
---@field ended_at integer|nil
```

父 workspace 的 `<ws>/.pide/runs-index.json`：`{ version = 1, runs = { [run_id] = { run_id, execution_workspace_id, execution_workspace_root, parent_thread_id, status, dedupe_key, summary, updated_at } } }`。source 与 execution 是同一 workspace 时两个文件都写（索引可从完整记录重建）。

写入约定：完整记录走执行 workspace store 的 `write_json("runs.json", …)`（同步、默认 fsync）；索引用 `write_json_debounced("runs-index.json", …)`（并由 `subagents.flush()` 与 `Store:close()` 同步刷盘）；读改写在同一 store 上串行完成；只读 workspace 由 `Store` 的可写检查拒绝（返回 `read_only`）。恢复时先对本 workspace 及引用本 source（按归一化 `source_workspace_root` 或 `execution_workspace_root` 匹配）的已打开执行 workspace 读 `runs.json` 并按 `probe_run_process` 对账（终态恢复为只读历史；非终态且进程已死记 `status = "failed"`、`partial = true`、`reason = "incomplete_after_restart"`、`recovered_state = "incomplete"`；非终态且进程存活记 `recovered_state = "detached_running"`）；再按 `runs-index.json` 的 `execution_workspace_root` 对尚未打开的执行 worktree 直接只读读取 `<execution_workspace_root>/.pide/runs.json` 对账状态/摘要/run 记录并清理其中已不存在的陈旧/幽灵索引项；索引缺失、损坏或与完整记录分歧时以完整记录为准并修正索引。停止失联进程前先校验 `exec_ws` 与 `source_ws` 均非只读，且 `probe.token_match == true`（对 `missing_start_token` / `host_mismatch` / `pid_reused` / 未验证 token 一律 fail-closed 拒绝发信号），POSIX 组信号前校验实时 PGID，并将 `persist_run` 错误原样上抛。

预算默认值与 `partial` 原因枚举（B2-2 定稿）：`subagents.max_turns = nil`、`max_wall_ms = nil`、`max_tokens = nil`、`max_cost_usd = nil`（未配置即禁用该项），`budget_summary_timeout_ms = 30000`；`opts.budget` 覆写合并在 `config.get().subagents` 之上（传 `false` 可显式禁用配置项）。触顶总结完成或中止进入 `budget_exhausted`（`partial = true`）时，`reason` 固定取 `"max_turns"` / `"max_wall_ms"` / `"max_tokens"` / `"max_cost_usd"` / `"summarize_timeout"` / `"summarize_steer_unconsumed"` / `"summarize_tool_call"`。

### 4. `queue.system` 项与 `enqueue_system`（B2-3；thread 域唯一写入方）

```lua
---@class PideSystemQueueItem
---@field id string          -- "s" .. seq，与 user lane 的 "q" 前缀区分
---@field lane "system"
---@field kind "run_result"|"background_result"|"plan_conflict"|"notice"
---@field text string        -- 折叠进 prompt 的正文
---@field source { domain: "subagents"|"background"|"thread", run_id?: string, task_id?: string, thread_id?: string }
---@field evidence string[]
---@field partial boolean|nil
---@field dedupe_key string
---@field delivered boolean
---@field created_at integer
---@field delivered_at integer|nil

thread.enqueue_system(thread_id, payload)  -- payload: { kind, text, source, evidence?, partial?, dedupe_key } → item|nil, err
```

- 持久化随 `threads.json` 的 `queue.system`（`thread/store.lua` 的 `serialize` 已整体带 `queue`）。
- 投递协议、入队去重（`queue.find_system_by_dedupe_key`）、用户队列隔离、模块落位与崩溃对账规范均已定稿，见 `### B0-2 system 投递协议`。

### 5. thread 域新增 API（B0-1 / B1-3 / B2-3 / B2-5 / B2-6 / D19 / D27）

```lua
thread.bind_run(run_id, thread_id, opts) -- opts?: { client?: table, controller?: PideRunController } → PideRunBindingInfo|nil, err；建立 run_id ↔ thread_id ↔ client 绑定并在传入新 client 时挂接到 Runtime
thread.unbind_run(run_id)                -- → boolean；解除绑定并交还 thread 命令写入权
thread.run_binding(run_id)               -- → thread_id|nil, PideRunBindingInfo|nil
thread.binding_for_thread(thread_id)     -- → run_id|nil, PideRunBindingInfo|nil
thread.binding_for_client(client)        -- → run_id|nil, PideRunBindingInfo|nil
thread.stop_bound_run(thread_id, opts?)  -- → boolean, err；按 `run_binding` 或 `th.run_id` 定位关联 run，调用 `subagents.stop(run_id)` 并在无活跃 run 时明确提示
thread.abort(thread_id)                  -- → { aborted: true }|nil, PideRunGateError|string|nil（取消当前 turn、不排空用户队列；run 活跃期间受命令门控）
thread.extension_ui_response(thread_id, reply) -- reply: { value?: string, confirmed?: boolean, cancelled?: true } → boolean, PideRunGateError|string|nil（应答 `pending_ui_request` 并恢复 `running`，必要时重折未挂载 `queue.system` 更新；run 活跃期间受命令门控）
thread.respond_ui(thread_id, reply)      -- → boolean, PideRunGateError|string|nil（应答挂起的 `extension_ui_request` 阻塞对话框；已 adopt 的子 thread 经 `run_binding` 路由至 `subagents.respond_ui`）
thread.get_history_entries(thread_id, opts) -- opts?: { branch_leaf_id?: string, entry_id?: string } → table[]|nil, err；离线读取指定 thread 分支/截断点的有序规范化消息（附最新 label，不启动 Pi；无 session 文件时回退 thread.messages）
thread.list_branches(thread_id)          -- → table[]|nil, err；离线读取指定 thread 会话 JSONL 的全部非 label 分支叶节点
thread.adopt_run(run_id, opts)           -- opts: { parent_thread_id?, fork_entry_id?, entry_lineage?, title?, execution_workspace_id?, provider?, model?, thinking? } → thread|nil, err；创建子 thread（origin = "subagent"）并写 run_id
thread.enqueue_system(thread_id, payload)
thread.workspace_pi_subagents_status(ws_id, opts) -- → PidePiSubagentsDetection；汇总 workspace 静态/运行期缓存/session JSONL 与离线消息的 `pi-subagents` 检测状态（不启动 Pi）
thread.pi_subagents_status(thread_id, opts)       -- → PidePiSubagentsDetection；查询指定 thread 所属 workspace 的 `pi-subagents` 检测状态
thread.parse_plan_patch(text)                     -- → PidePlanPatch|nil, PidePlanPatchError|nil；从助手回复提取单个 `pide-plan-patch` / `json pide-plan-patch` 围栏 JSON 块（0 块返回 nil, nil；>1 块或非法 JSON 返回错误）
thread.apply_plan_patch(thread_id, patch, opts)   -- → PidePlanPatchResult, err|nil；按 `expected_revision` CAS + schema/DAG/`in_progress` 校验原子应用结构化计划 patch（已同步 plan doc 时同步更新；冲突记 `queue.system` 并提示，不触发模型调用）
thread.begin_step_commit(thread_id, step_id, opts) -- → PideStepBaseline|nil, err；记录步骤起始 HEAD、`git status --porcelain=v1 -z -uall` 条目与文件 SHA-256 指纹及工作区 buffer 快照
thread.record_step_write(thread_id, step_id, rel_path) -- → string|nil, err；登记并归一化步骤内已证明归属的 workspace 相对写入路径
thread.record_step_unknown_write(thread_id, step_id, reason?) -- → boolean, err；显式标记步骤出现未知写集合（fail-closed）
thread.commit_step(thread_id, step_id, opts)      -- → PideStepCommitResult；校验 `plans.auto_commit`、只读、干净基线（D19）与五源独占检查并提交前复检，仅对已证明路径执行 `git add -- <paths...>` 与 `git commit --only -- <paths...>`，持久化 `step_commits` 与 plan 步骤记录
thread.build_plan_pr_report(thread_id, opts)      -- → PidePlanPrReport|nil, err；聚合计划目标、步骤提交 SHA、变更文件与验证记录，生成并保存 PR 用的 Summary / Changes / Testing 结构与 Markdown
thread.get_plan_pr_report(thread_id)              -- → PidePlanPrReport|nil, err；读取已生成并保存的计划 PR 报告
thread.workspace_busy(ws_id, opts?)               -- → boolean, reason|nil, details|nil；reason ∈ background_task | subagent_run | active_thread | user_edit | dirty_baseline | external_change | external_modification_after_tool | unknown_write_set
```

- 绑定表位于 `lua/pide/thread/run_binding.lua`，维护 `by_run` / `by_thread` / `by_client` 三张互斥内存索引表（以 `client.id` 或 client 引用为键），对外返回 `PideRunBindingInfo = { run_id, thread_id, client }` 快照；绑定时订阅 `client` 的 `on_exit` 事件，在 `unbind_run`、client 退出、`thread.reset()` 与重启对账时清理。
- run 活跃期间由 `run_binding.gate` 门控用户写入入口：`send` 按模式路由到 `controller.prompt` / `steer` / `follow_up`，`extension_ui_response` / `withdraw_queue_item` / `abort` / `stop` / `interrupt` / `compact` / `respond_ui` / `set_model` / `set_thinking` 路由到 `controller` 同名处理器；未提供对应处理器时返回 `PideRunGateError = { code = "run_active", run_id, thread_id, command, message }`。
- **用户编辑、外部进程变化与未知写集合的检测手段（B3-3 定稿）**：
  - **基线快照与全步骤独占追踪（`begin_step_commit`）**：记录 `HEAD` SHA、`git status --porcelain=v1 -z -uall` 全部条目（排除 `.pide/`）、对应文件的 `uv.fs_lstat` 元数据（`type`/`size`/`mtime`/`mode`）与原始字节 `sha256` 指纹、workspace 内所有已加载普通文件 buffer 的 `{ bufnr, rel_path, changedtick, modified }`，以及步骤起始时即存在的并发执行者；步骤运行期间通过 `subagents.on_event`、`background.on_event` 与 thread 启动/状态流转调用 `note_workspace_actor`，一旦同 workspace 出现其他并发 thread / 子代理 run / 后台任务（即使在 `commit_step` 前已结束），永久污染 `baseline.concurrent_actor_seen`；计划项进入 `in_progress` 且 `plans.auto_commit = true` 时自动捕获基线，步骤完成（`done`）时自动尝试 `commit_step`（拒绝时不阻断 plan 更新），全部计划项完成后自动生成并保存 `th.plan_pr_report`。
  - **五源独占检查与干净基线（`check_exclusivity` / `workspace_busy`）**：
    1. 后台任务：`background.active_tasks(ws_id)` 非空或步骤期间曾观测到同 workspace 后台任务 → `background_task`；
    2. 子代理 run：`subagents.active_runs(ws_id)` 中存在或步骤期间曾观测到除步骤自身绑定 `run_id` 外的活跃 run → `subagent_run`；
    3. 同 workspace 活跃 thread：除当前 `thread_id` 外存在或步骤期间曾观测到 `running` / `needs_input` 态 thread → `active_thread`；
    4. 用户编辑：workspace 内任意已加载普通文件 buffer 处于 `modified == true`，或基线已存在 buffer 的 `changedtick` 推进且路径不在已证明写集合内，或基线时 `modified == true` 的 buffer 在步骤期间被保存 → `user_edit`；
    5. 干净基线、外部变化、工具后篡改与未知写集合：严格遵守 D19（`baseline 干净`），若基线已存在任何未提交、已暂存或未跟踪改动（`next(baseline.entries) ~= nil`）→ `dirty_baseline`；`HEAD` 变化或步骤期间外部写入 git index → `external_change`；`observe_tool_event` 仅在 `tool_execution_start` 按 `tool_call_id` 缓存 `write`/`edit` 路径，仅当 `tool_execution_end` 且 `not ev.is_error` 时才写入 `attributed_writes` 并捕获工具后文件内容 `sha256`（`attributed_hashes`）与 Neovim buffer `changedtick` 快照（`attributed_buffers`），`commit_step` 校验每个已归属文件的实时内容哈希与 buffer `changedtick`，若工具调用后被外部进程或用户再次修改 → `external_modification_after_tool`；步骤中出现未在已证明写集合内的变更路径，或执行了 `bash` 等不可证明精确写集合的工具（只读工具 `read`/`grep`/`find`/`ls` 放行，其余工具 fail-closed）→ `unknown_write_set`。
  - **提交前复检与回滚**：先精确暂存 `git add -- <delta_paths...>`（绝不使用 `git add -A` / `git add .`），紧接着再次校验五源独占、索引仅含精确 `delta_paths` 且工作区无二次漂移（`y == " "` 且指纹一致，并对已暂存的 `R` 重命名条目的 `orig_path` 予以放行），再执行 `git commit --only -m <msg> -- <delta_paths...>`；任一环节失败或漂移立即 `git reset -q HEAD -- <delta_paths...>`（unborn 分支用 `git rm --cached -q --`）还原暂存区。

### 6. background 门面（rank 12）与 `background.json`（B3-6）

```lua
background.setup(opts?)               -- 合并配置、注册 workspace.on_open 自动恢复与 VimLeavePre 钩子 → settings
background.start(opts)                -- opts: { ws_id?, parent_thread_id?|thread_id?, command = string|string[], cwd?, reason, dedupe_key?, env?, log_cap_bytes?, task_id? } → task|nil, err
background.list(ws_id?)               -- → PideBackgroundTask[]
background.active_tasks(ws_id?)       -- → PideBackgroundTask[]（status ∈ { "running", "detached_running" }）
background.get(task_id)               -- → PideBackgroundTask|nil
background.output(task_id, opts?)     -- opts: { offset?: integer, max_bytes?: integer, tail_lines?: integer } → PideBackgroundOutput|nil, err
background.stop(task_id, opts?)       -- → boolean, err
background.stop_all(opts?)            -- opts?: { ws_id?: string, ... } → integer
background.restore_workspace(ws)      -- 读取 background.json 并探测遗留进程，更新持久化记录 → PideBackgroundTask[], err|nil
background.on_event(fn)               -- → unsubscribe
background.on_flush(fn)               -- → unsubscribe
background.format_leave_notice(tasks?) -- → string|nil
```

`<ws>/.pide/background.json`：`{ version = 1, tasks = { [task_id] = PideBackgroundTask } }`

```lua
---@class PideBackgroundTask
---@field task_id string
---@field ws_id string
---@field workspace_root string
---@field thread_id string|nil
---@field parent_thread_id string|nil
---@field command string[]
---@field cwd string
---@field reason string
---@field status "running"|"completed"|"failed"|"stopped"|"detached_running"|"exited"
---@field pid integer|nil
---@field pgid integer|nil
---@field host string|nil
---@field start_token string|nil
---@field exit_code integer|nil
---@field signal integer|nil
---@field log_path string        -- workspace 相对路径：.pide/background/<task_id>.log
---@field log_cap_bytes integer
---@field log_truncated boolean
---@field started_at integer
---@field ended_at integer|nil
---@field dedupe_key string|nil
---@field recovered boolean

---@class PideBackgroundOutput
---@field task_id string
---@field ws_id string
---@field reason string
---@field status string
---@field exit_code integer|nil
---@field signal integer|nil
---@field log_path string
---@field text string
---@field offset integer
---@field next_offset integer
---@field size integer
---@field truncated boolean
```

- **日志上限与轮转策略（定稿：B3-6）**：
  - 每任务独立日志路径 `<ws>/.pide/background/<task_id>.log`（相对路径 `log_path = ".pide/background/<task_id>.log"`）。
  - 进程经 `process.spawn_redirected`（`uv.spawn`）启动：stdout 与 stderr 直接重定向到以追加模式（`O_APPEND`）打开的日志文件 fd、stdin 重定向到 `/dev/null`（Windows 为 `NUL`），POSIX 下 `detached = true` 且 `proc:unref()`，不持有任何 Neovim 管道，宿主正常退出或崩溃后不触发 SIGPIPE/EPIPE、进程继续存活并写日志；Windows 下 `detached = false` 保留在 libuv Job Object 内防孤儿树（见 D31）。
  - 上限由 `task.log_cap_bytes`（默认 `config.get().background.log_cap_bytes = 1048576` = 1 MiB）约束，采用**原地尾部截断（in-place tail truncation）**在运行期定时（unref 定时器）、进程退出与可写 workspace 的 `output()` 读取时保留末尾最多 `log_cap_bytes` 字节，不重命名文件、不中断运行中子进程的追加 fd，截断后置 `log_truncated = true`；只读 workspace 下绝不写盘或修改日志。`background.output` 同样按 `log_cap_bytes` 上限有界读取，支持 `offset` / `max_bytes` / `tail_lines` 并始终返回 `reason`、`status`、`exit_code` 与 `log_path`。
  - 重启恢复与防 PID 重用：启动时采集 OS 进程标识（Linux `/proc/<pid>/stat` starttime + pgrp、macOS/BSD `ps` lstart + pgid、Windows `Get-Process` StartTime FileTimeUtc）写入 `start_token` / `pgid` / `host`；`restore_workspace(ws)` 对持久化 `"running"` 任务探活——仍存活标 `"detached_running"`（可查日志、按 `task_id` 精确停止，并由 unref 轮询定时器在可写 workspace 下持续执行 `log_cap_bytes` 截断、进程退出后自动收敛为 `"exited"` 落盘并派发 `background_result`），已终止或 PID 已被复用标终态（`"completed"` / `"failed"` / `"exited"`，`recovered = true`）并落盘；`stop(task_id)` 对 `detached_running` 任务必须校验 `host` + `start_token` + `pgid`，失配或缺失时 fail-closed 拒绝发信号。
- 事件：`ev.type == "background_result"`，payload `{ task_id, ws_id, thread_id, parent_thread_id, status, exit_code, signal, reason, log_path, evidence = { log_path }, summary, dedupe_key }`；thread 域订阅后经 `enqueue_system`（`kind = "background_result"`）写入发起 thread 的 `queue.system`，不触发额外模型调用。

### 7. `reviews.json`：ReviewRun 与 Finding（B2-8；D34）

`<ws>/.pide/reviews.json`：`{ version = 1, review_runs = { [review_run_id] = PideReviewRun }, findings = { [finding_id] = PideFinding } }`

```lua
---@class PideBlastRadius
---@field changed_files string[]
---@field grep_hits { term: string, path: string, line: integer, text: string }[]
---@field finding_evidence { finding_id: string|nil, path: string, line_start: integer, line_end: integer, evidence: PideFindingEvidence|string|nil }[]

---@class PideReviewRun
---@field review_run_id string
---@field ws_id string
---@field thread_id string                 -- 发起审查的 thread
---@field target_thread_id string|nil      -- 可选返工目标 implementer thread
---@field run_id string|nil                -- reviewer subagent run
---@field requirement { kind: "issue"|"plan"|"task_spec"|"dispatch", ref: string, path?: string, revision?: string }|nil
---@field scope { kind: "uncommitted"|"branch"|"commit"|"merge_base"|"refs", base_ref: string, head_ref: string|nil, head_snapshot?: string }
---@field base_ref string|nil
---@field head_ref string|nil
---@field head_sha string|nil
---@field snapshot_sha string|nil
---@field axes { standards: boolean, spec: boolean }
---@field baseline { kind: "commit"|"snapshot", ref: string, recorded_at: integer }|nil
---@field parent_review_run_id string|nil  -- 增量复审指向的前置 ReviewRun
---@field incremental boolean|nil
---@field blast_radius PideBlastRadius|nil -- D16 blast radius（changed_files + 文本 grep_hits + finding_evidence）
---@field rework_route "follow_up"|"subagent"|nil
---@field rework_thread_id string|nil
---@field rework_run_id string|nil
---@field rework_finding_ids string[]|nil
---@field status "running"|"completed"|"failed"|"cancelled"
---@field created_at integer
---@field updated_at integer

---@class PideFindingDispatch
---@field run_id string
---@field thread_id string|nil
---@field role string|nil
---@field created_at integer

---@class PideFinding
---@field finding_id string
---@field review_run_id string
---@field comment_id string|nil             -- 落库后的 C-<id>
---@field file string
---@field side "base"|"modified"
---@field range { start_line: integer, end_line: integer }
---@field base_ref string|nil
---@field target_ref string|nil
---@field head_ref string|nil
---@field axis "standards"|"spec"|nil
---@field severity "must_fix"|"should_fix"|"nit"
---@field evidence { kind: "file_line"|"command_output"|"spec_clause", ref: string, text?: string }
---@field summary string
---@field revision string|nil               -- 产生时的基线 revision
---@field dispatched_run_id string|nil      -- 最近一次派发修复子代理的 run_id
---@field dispatched_thread_id string|nil   -- 最近一次派发修复子代理的 child thread_id
---@field dispatched_at integer|nil         -- 最近一次派发时间戳
---@field dispatched_runs PideFindingDispatch[]|nil -- 全量派发追溯列表
```

- `review` 门面提供 `build_finding_subagent_opts(ws_id, review_run_id, finding_id, opts)`、`dispatch_finding_subagent(ws_id, review_run_id, finding_id, opts)`（统一经 `ui.build_task_package` + `ui.open_subagent_create` 发起并在 `on_spawn` 写回 `reviews.json`）、`get_finding_dispatches(ws_id, review_run_id, finding_id)` 与 `find_by_run_id(ws_id, run_id)` 双向追溯。

- `requirement` 是 Spec 轴的原始要求来源：当 `axes.spec ~= false` 时强制要求合法 `requirement`（`kind ∈ { "issue", "plan", "task_spec", "dispatch" }` 且 `ref` 非空），缺失或格式非法时拒绝发起并给出清晰错误提示；`axes.spec = false`（仅 Standards 轴）时允许省略 `requirement`。
- `severity` 枚举定稿为 `"must_fix" | "should_fix" | "nit"`。
- `head_snapshot` 是 `uncommitted` 场景的可 diff 快照提交 SHA，定稿为通过临时 `GIT_INDEX_FILE`（`<tmp>/pide-snap-index-<token>`，全路径清理）生成的真实 Git commit SHA：先对临时索引执行 `git read-tree HEAD`（仓库已有提交时）与 `git add -A`（仅写入临时索引，不改动真实 `.git/index`、`HEAD` 或工作区），再 `git write-tree` → `git commit-tree <tree_sha> [-p <head_sha>] -m "pide uncommitted review snapshot"`（带 `GIT_AUTHOR_*` / `GIT_COMMITTER_*` 兜底）得到 40 位 commit SHA；该 SHA 可直接用于 `git diff <snap_sha>`（计算快照后的增量修复 diff）、`git show <snap_sha>:<path>` 与 `workspace.resolve_base_ref`。`baseline` 在每次创建 `ReviewRun` 时自动记录——ref↔ref 范围为 `{ kind = "commit", ref = scope.head_ref, recorded_at }`，`uncommitted` 范围为 `{ kind = "snapshot", ref = scope.head_snapshot, recorded_at }`，且 `uncommitted` 下的 `finding.head_ref` 同样指向该 `<snap_sha>`。
- finding 落评论的字段按 D15：`persisted = "sent"`、`confirmation = "pending"`、`messages[1].role = "agent"`、`origin = "reviewer"`、`draft_follow_up = nil`、`selected = false`、`target_thread_id` 指向发起 thread；评论新增 `target_ref` / `head_ref` / `review_run_id` / `origin` / 证据 / revision 并进 `comments/store.lua` 的 `serialize`；经 `comments.create_reviewer_finding` 创建且**不新增评论状态**。
- **reviewer 输出通道与解析失败处理（定稿：B2-8c）**：
  - 单个 `role = "reviewer"` subagent run（默认只读工具 `{ "read", "grep", "find", "ls" }`）在单份 `instructions` 中同时携带 Standards（`standards`）与 Spec（`spec`）两轴指令，在最终 assistant 回复末尾输出**唯一一个**围栏 JSON 块（info string 为 `pide-review-findings` 或 `json pide-review-findings`）：
    `{ "version": 1, "findings": [{ "axis": "standards"|"spec", "severity": "must_fix"|"should_fix"|"nit", "file": string, "side"?: "modified"|"base", "range": { "start_line": int, "end_line": int }, "title"?: string, "summary": string, "evidence": { "kind": "file_line"|"command_output"|"spec_clause", "ref": string, "text"?: string }, "requirement_ref"?: string, "suggestion"?: string }], "observations"?: any[] }`（解析器同时兼容 `P0`/`P1`/`P2` 严重度别名、`path`/`line_start`/`line_end`/`message` 字段别名以及具体 `path:line` 字符串证据）。
  - **证据门槛**：每条正式 finding 必须附具体可核验证据（拒绝空白、占位符如 `N/A`/`TBD`/`none`、无行号的 `file_line` 或无具体内容的 `command_output`）；不满足证据或 schema 校验的条目与 `observations[]` 一律归入 `dropped_observations`（计入 `unverified_count`），**绝不**写入 `reviews.json` 正式 finding 列表，也**绝不**创建评论。
  - **解析失败处理**：缺失围栏块、存在多个 `pide-review-findings` 块、围栏未闭合、JSON 语法错误、版本不支持或 `findings` 非数组时，整批拒绝解析并将 `ReviewRun.status` 置为 `"failed"`（不落 finding、不创建评论、不静默退化为空审查）；合法块内 `"findings": []` 视为通过审查并置 `"completed"`。
  - 门面 API：`review.start_reviewer_run(opts)`、`review.parse_reviewer_output(text, opts)`、`review.land_findings(review_run_id, input, opts)`、`review.get_reviewer_result(review_run_id)`、`comments.create_reviewer_finding(ws_id, opts)`。
- **修复循环与增量复审（定稿：B2-9）**：
  - 返工路由经 `review.decide_rework_route(ws_id, review_run, opts)` 与 `review.route_rework(ws_id, review_run_id, opts)` 显式执行：**`opts.steer == true` / `opts.mode == "steer"` 一律 fail-closed 拒绝**；目标 thread 同 workspace、未被活跃 run 绑定且未处于 `needs_input` 状态时走 `"follow_up"`（`thread.send(..., { steer = false })`），否则或显式 `mode = "subagent"` 时创建并 adopt 新子代理 Thread 并记录双向 finding 派发追溯；返工路由记录（`rework_route` / `rework_thread_id` / `rework_run_id` / `rework_finding_ids`）持久化到 `reviews.json`。
  - 增量范围经 `review.compute_incremental_scope(ws_id, prior_review_run_id, opts)` 从前置 `ReviewRun` 的 `snapshot_sha or head_sha` 计算 `base_ref..head_ref`：存在未提交修改（含暂存、未暂存与未跟踪文件）时经临时 `GIT_INDEX_FILE` 捕获新快照提交（不改 `.git/index` 与 `HEAD`），工作区干净时取当前 `HEAD`。
  - `review.compute_blast_radius(ws_id, base_ref, head_ref, prior_findings, opts)` 严格按 D16 只产出 `{ changed_files, grep_hits, finding_evidence }`（有界字面文本 `git grep -F`，零 AST/调用图分析）。
  - `review.start_incremental_rereview(ws_id, prior_review_run_id, opts)` 串联增量范围、D16 blast radius 与前置 findings 注入单 run Standards+Spec reviewer，创建关联 `parent_review_run_id`、`incremental = true` 的新 `ReviewRun` 并落库剩余/新增 finding。

### 8. plan 模型与 patch ops（B3-0 / B3-2；D18）

plan 随 `thread.plan` 持久化在 `threads.json`（`thread/store.lua` 的 `build_thread` / `serialize` 已带 `plan`）：

```lua
---@class PidePlan
---@field revision integer
---@field goal string
---@field items PidePlanItem[]
---@field loose PidePlanItem[]
---@field updated_at integer

---@class PidePlanItem
---@field id string
---@field title string
---@field completion string|nil
---@field status "pending"|"in_progress"|"delegated"|"done"|"dropped"
---@field blocked_by string[]
---@field run_id string|nil        -- delegated 必填
---@field thread_id string|nil     -- delegated 必填
---@field steps PidePlanStepRecord[]

---@class PidePlanStepRecord
---@field revision integer         -- 重开步骤追加新记录，不改写旧记录
---@field status "pending"|"running"|"done"|"failed"
---@field owner string|nil         -- thread_id / run_id / "user"
---@field brief string|nil
---@field completion string|nil
---@field summary string|nil
---@field verification { command?: string, result?: string, ok?: boolean }|nil
---@field commit_subject string|nil
---@field refs { files?: string[], specs?: string[], changes?: string[], commits?: string[] }|nil
---@field review { review_run_id?: string, status?: string, feedback?: string }|nil
---@field started_at integer|nil
---@field ended_at integer|nil

---@class PidePlanPatch
---@field expected_revision integer
---@field ops PidePlanPatchOp[]
-- op: { op = "set_goal", goal }
--     { op = "add_item", item = { id?, title, completion?, status?, blocked_by?, run_id?, thread_id? }, loose?: boolean }
--     { op = "update_item", id, set = { title?, completion?, status?, blocked_by?, run_id?, thread_id?, loose? } }
--     { op = "remove_item", id }
--     { op = "set_status", id, status, run_id?, thread_id? }
--     { op = "set_blocked_by", id, blocked_by }
--     { op = "reorder", ids, loose?: boolean }
```

```lua
thread.parse_plan_patch(text)                             -- 提取单个 `pide-plan-patch` / `json pide-plan-patch` 围栏 JSON 块 → PidePlanPatch|nil, PidePlanPatchError|nil
thread.apply_plan_patch(thread_id, patch, opts)           -- 校验 `expected_revision` CAS、op schema、DAG 与 `in_progress` 约束后原子应用并持久化（已同步 plan doc 时同步更新）→ PidePlanPatchResult, err|nil
thread.record_plan_step(thread_id, item_id, record, opts) -- 记录/更新当前步骤修订（不可改写旧历史，支持 expected_revision CAS 与单调 revision 递增）→ PidePlanStepRecord|nil, err
thread.reopen_plan_step(thread_id, item_id, opts)         -- 追加 revision = prev + 1 新记录，不改写旧记录；item 为 done/dropped 时默认置回 pending → PidePlanStepRecord|nil, err
thread.delegate_plan_item(thread_id, item_id, run_id, child_thread_id, opts) -- 将条目置为 delegated 并持久化 run_id 与 thread_id（同步已生成的 plan doc）→ PidePlanItem|nil, err
thread.get_plan_steps(thread_id, item_id)                 -- 返回按 revision 升序的步骤执行记录副本 → PidePlanStepRecord[]|nil, err
thread.nudge_plan(thread_id, opts)                        -- 按 thread 状态分流推进计划步骤（opts: { item_id?, message?, reason?, dedupe_key? }）→ PidePlanNudgeResult|nil, err
```

校验：`expected_revision` 不等即拒绝（CAS）；`blocked_by` 引用必须存在且无环；`in_progress` 最多一个；`delegated` 必须同时带 `run_id` 与 `thread_id`；`steps[].revision` 严格递增且旧修订只读。冲突处理按 D18：记 `queue.system`（`kind = "plan_conflict"`）并在 Thread 视图提示，不自动触发模型调用。

Nudge 触发条件与分流规则（定稿：B3-2）：

- **触发时机**：用户或上层工作流在具备计划的 thread 上显式调用 `thread.nudge_plan(thread_id, opts)`（如恢复空闲/中断步骤、重开步骤后推进、或阻塞项/子代理完成后推进下一就绪步骤）；不因 CAS 冲突自动触发，也不在 `needs_input` / `failed` 态触发模型调用。
- **目标项选择**：若指定 `opts.item_id` 则定位该项（不存在报错）；否则优先取当前 `in_progress` 项，其次取 `ready_plan_items(plan)` 首项；无可执行项时返回 `{ action = "skipped", reason = "no_actionable_item" }`。
- **状态分流**：
  - `idle` / `unread` / `interrupted`：经 `thread.send(..., { mode = "prompt" })` 直发（`action = "sent"`）；
  - `running`：经 `thread.send(..., { mode = "follow_up" })` 排入 `follow_up` 队列，绝不以 `steer` 打断当前轮次（`action = "queued_follow_up"`）；
  - `needs_input`：跳过，返回 `{ action = "skipped", reason = "needs_input" }`，零发送、零队列变更且保留 `pending_ui_request`；
  - `failed`：跳过，返回 `{ action = "skipped", reason = "failed" }`，零发送、零队列变更。
- **门控与提示词**：只读 workspace 返回 `"read_only"`；活跃 run 绑定经 `thread.send` 的 `run_binding.gate` 路由或拒绝；提示词包含 `[Plan rev=N]`、目标项 ID/标题/状态、完成条件与最新步骤修订摘要。

### 9. `pide.pr` 门面（rank 50；L4 入口只调门面）

```lua
pr.preflight(ws_id, opts) -- opts?: { base_ref?: string } → { ok, blockers, warnings, base_ref, head_ref, branch, upstream, dirty, unpushed, has_conflicts, ahead, behind, repo? }
pr.compose(ws_id, opts)   -- opts: { base_ref?, head_ref?, media?: string[], extra_evidence?: string|string[], ephemeral_runner?: fun(opts): table } → { title, body, evidence = string[], source, fallback, fallback_reason?, template_path?, base_ref, head_ref, changed_files, media }|nil, err（复用 run_ephemeral）
pr.submit(ws_id, opts)    -- opts: { title, body, draft?: boolean, authorized: boolean, base_ref?, base_branch?, branch?, remote?, preflight?, push_runner? } → { url?: string, draft?: boolean, pushed?: boolean, compare_url?: string, blockers?: string[], error?: string }, err|nil
pr.create(ws_id, opts)    -- L4 入口（:PidePrCreate 与 ⋯ 菜单「Create PR」，亦兼容 pr.create(opts)）；preflight → compose → preview.open → 显式授权 → submit
pr.current_preview()      -- → table|nil（当前打开的 PR 预览浮窗会话句柄）
pr.save_active_editor()   -- → boolean（:PideSend 在 PR 预览浮窗内触发显式授权步骤）
pr.set_gh_runner(fn)      -- 可注入 mock `gh` 执行器（nil 还原为默认 `pide.process` 路径）
pr.set_push_runner(fn)    -- 可注入 mock `git push` 执行器（nil 还原为默认 `git -C <root> push -u <remote> <branch>`）
```

- **preflight 判定项（已定稿）**：
  - **Blockers（任一命中即 `ok = false`）**：`no_workspace`（无活跃 workspace）、`not_git_repo`（非 git 工作区）、`no_head_commit`（无 HEAD 提交）、`detached_head`（HEAD 游离）、`dirty_tree`（`git status --porcelain` 非空）、`missing_base_ref`（无法解析基准引用）、`no_commits_ahead`（`base_ref..HEAD` 提交数为 0）、`base_conflict`（`git merge-tree` 检测到与 `base_ref` 冲突）、`gh_unavailable`（未找到 `gh` CLI）、`gh_auth`（`gh auth status` 失败）、`gh_repo`（`gh repo view` 失败）。
  - **Warnings（提示但不阻塞）**：`no_upstream`（分支无 `@{u}`，置 `upstream = nil, unpushed = true`）、`unpushed_commits`（相对 `@{u}` 有未推送提交，置 `unpushed = true`）、`base_behind`（`behind > 0` 但无合并冲突）。
  - **`base_ref` 默认解析顺序**：显式 `opts.base_ref` → `gh repo view` 返回的 `defaultBranchRef`（优先 `origin/<branch>`，否则 `<branch>`）→ `refs/remotes/origin/HEAD` → `origin/main` / `origin/master` / `main` / `master` → `ws.base_ref`。
- **PR 模板查找顺序与 body 合成（已定稿）**：
  - 模板按固定顺序查找首个可读非空文件：`.github/pull_request_template.md` → `.github/PULL_REQUEST_TEMPLATE.md` → `docs/pull_request_template.md` → `PULL_REQUEST_TEMPLATE.md`。
  - 证据收集优先通过 `review.resolve_scope` 解析 `merge_base` 范围（解析失败时回退为 `"refs"` 范围，取 `scope.base_ref..scope.head_ref` 真实变更，结合 `review.discover_ref_changes`、`git diff --stat`、`git log`、可选 `extra_evidence` 与 plan 验证记录）；通过 `thread.run_ephemeral` 合成，失败时回退确定性结构化模板（包含 `Summary` / `Changes` / `Testing` / `Merge Danger`）；`media` 归一化为仓库内相对路径，**仅在 `media` 非空时包含 `UI Media` 段，空则省略**。
- **PR 预览、显式授权与提交/兜底（已定稿：B3-4b）**：
  - **预览与编辑浮窗（`pr/preview.lua`）**：基于 `pide.ui` 打开可编辑 Markdown 浮窗（首行 `Title: <title>` + 正文），支持实时编辑 title/body、`<C-x>d` 切换 `--draft` / `--ready`、`<C-x>m` 打开 workspace 图片选择器（扫描 `.png`/`.jpg`/`.jpeg`/`.gif`/`.webp`，排除 `.git/` 与 `.pide/`，按仓库内相对路径同步 `## UI Media` 段并在清空时省略该段，无图床上传）、`<C-CR>` / `<C-x><CR>` / `:PideSend` 进入显式授权确认浮窗、`<Esc>` 关闭取消。
  - **pide 侧显式授权**：确认浮窗默认停在 `Cancel`，展示精确 `remote`、`branch`、`base`、推送命令（需推送时显示 `git push -u <remote> <branch>`）与 `--draft`/`--ready` 模式；仅当用户显式确认授权后才以 `authorized = true` 调用 `pr.submit`（绝不自动 push、不由 agent 自行 push、不引入 token 管理）。
  - **提交与 compare URL 兜底**：`pr.submit` 对 `authorized ~= true` fail-closed 拒绝（返回 `{ error = "pr_submit_unauthorized" }`，零 push/gh 调用）；`authorized == true` 且分支未推送或无 upstream 时先经可注入 runner 执行 `git push -u <remote> <branch>`，随后调用 `gh pr create --base <base_branch> --head <branch> --title <title> --body <body>`（`draft == true` 时附加 `--draft`），成功返回 `{ url, draft, pushed }`；push 或 `gh pr create` 失败时解析 `remote`（SSH `git@host:owner/repo.git`、`ssh://`、`https://`、`git://`）或 `gh repo view` JSON 生成 `https://<host>/<owner>/<repo>/compare/<base>...<branch>?expand=1` 并返回 `{ compare_url, error, draft, pushed }`。

### 10. Ex 命令与 buffer-local 键位

现有命令：`PideSend`、`PideTabNext`、`PideTabPrev`、`PideTab`、`PideReview`、`PideReviewClose`、`PideReviewToggleSide`。新增：

| 命令 | 任务 | 作用 |
| --- | --- | --- |
| `:PideAttachImage [path]` | B1-7 | 给当前 Thread 草稿附加图片或打开图片选择浮窗 |
| `:PideSubagent` | B2-7 | 打开统一「创建子代理任务」浮窗（无参 = 空任务包） |
| `:PideReviewScope` | B2-8 | 打开审查范围选择浮窗（`uncommitted` / `branch` / `commit` / `merge_base` / `refs`） |
| `:PideReviewRun` | B2-8 | 发起 reviewer（缺原始要求来源时拒绝） |
| `:PidePlan` | B3-0 | 打开当前 Thread 的主区域 plan 可编辑视图 |
| `:PidePlanReview` | B3-1 | 加载 plan doc 到主工作区 |
| `:PidePrCreate` | B3-4 | PR 编排（preflight → 预览 → 授权 → `gh`） |
| `:PideWorkspaceAttach` | B3-5 | External 接管已有 worktree |
| `:PideWorkspaceRename` / `:PideWorkspaceArchive` / `:PideWorkspaceRestore` | B3-5 | Workspace 生命周期 |
| `:PideWorktreeHandoff [branch]` | B3-5 | 从已有或合并 thread 创建 Managed worktree 并交接上下文 |
| `:PideBackground` | B3-6 | 打开 Shelf 的 Background 页 |

buffer-local 键（现有键位已核实，新增键均未占用）：

| Buffer | 现有键 | 新增键 | 任务 |
| --- | --- | --- | --- |
| Thread buffer | `i` `<Tab>` `<S-Tab>` `n` `f` `r` `<CR>` `gf` `.` | `a` 附加/管理 prompt 图片（B1-7）；`P` 打开 plan 视图；`s` 拆分 skill 派生子代理；`X` 停止选中 thread 的 run | B1-7 / B3-0 / B2-7 / B2-5 |
| Thread Tree | `j` `k` `<Down>` `<Up>` `p` `f` `m` `q` `<Esc>` | `<CR>` / `<Space>` 展开/折叠历史节点；`f` 改为任意节点 fork；`s` 历史节点派生子代理；`X` 停止 | B1-3 / B2-7 / B2-5 |
| 左导航 Threads | `<CR>` | `X` 停止选中 thread 的 run | B2-5 |
| Shelf（Queue ⇄ Background） | `r`（Queue） | `<Tab>` / `1` / `2` Queue ⇄ Background 切页；`<CR>` 查看有界日志、`X` 停止任务（Background） | B3-6 |
| Comment Dock | `<Space>` `e` `T` `s` `S` `<CR>` `t` `r` `R` `d` | `a` 用选中评论 / review finding 打开统一子代理创建浮窗 | B2-7 / B2-8 |
| `:PideReview` 只读 diff 窗格 | `q` `<Tab>` `]f` `[f` | `a` 为当前光标或选中的 review finding 打开修复子代理创建浮窗 | B2-8 |
| plan 视图（主区域） | — | `j` `k` `<Down>` `<Up>` 移动；`g` 编辑目标；`a` 新增结构化条目；`A` 新增 loose 条目；`e` 编辑选中条目；`c` 编辑完成条件；`x` 选择状态；`b` 编辑 `blocked_by`；`m` 在 `items`/`loose` 间移动；`d` 删除条目；`s` 经统一创建浮窗派发选中条目为子代理；`S` 经统一创建浮窗并行派发所有无阻塞条目；`q` `<Esc>` 返回 | B3-0 |
| PR 预览浮窗 | — | `<C-x>d` 切换 `--draft`/`--ready`；`<C-x>m` 选择 workspace 图片媒体；`<C-CR>`/`<C-x><CR>`/`:PideSend` 打开显式授权确认；`<Esc>` 关闭 | B3-4 |

除 `<leader>ap` 外不新增 leader 键；Comment Dock 仍只承载评论列表，子代理入口只打开浮窗。

### 11. Worktree 上下文交接与 `pide-side-workspace-request` 协议（B3-5；D22）

```lua
merge.enable()                                   -- 订阅 thread.on_turn_complete（L4 组合根仅调 enable/reset）
merge.reset()                                    -- 退订 on_turn_complete 并重置 merge wizard
merge.build_handoff_package(source_thread_id, opts) -- → pkg|nil, err, plan_copy
merge.format_handoff_context(pkg)                -- → Markdown 上下文文本
merge.parse_side_workspace_request(text)         -- → req|nil（仅接受白名单字段，丢弃伪造的 authorized/requested_by）
merge.handoff_to_worktree(opts, cb)              -- 创建 Managed worktree、执行 Thread、.pide/handoff.json 与 plan doc
merge.request_side_workspace(opts, cb)           -- fail-closed 授权弹窗（默认 Cancel），批准后执行 handoff 并启动首轮
```

- **围栏块协议**：非中止助手轮次完成时（`turn_info.stop_reason ~= "aborted"`），`merge/handoff.lua` 扫描首个闭合的 ```` ```pide-side-workspace-request ```` 或 `~~~pide-side-workspace-request` 围栏块，支持 JSON 对象或 `key: value` / `key = value`（含缩进列表 `- ...`）载荷。
- **白名单字段**：字符串 `name` / `branch` / `path` / `base_ref` / `reason` / `goal` / `summary` / `task` / `initial_prompt` / `title`；布尔 `start` / `open`；字符串列表 `assumptions` / `acceptance_criteria` / `done_criteria`；冲突列表 `unresolved_conflicts` / `conflicts`（至少包含 `branch` / `name` / `reason` / `goal` / `task` / `initial_prompt` / `summary` 之一才生效）。
- **fail-closed 授权与错误提示**：解析器丢弃任何模型伪造的 `authorized` / `requested_by` 字段；回调固定以 `requested_by = "agent"`, `authorized = false` 调用 `merge.request_side_workspace`。授权确认默认停在 `Cancel / Deny (default)`，拒绝返回 `"side_workspace_denied"` 且零 worktree/workspace/thread 副作用；批准后同步 plan doc，按 `pkg.execution.plan_doc_path` 重新格式化 `handoff_context`，经 `thread.update_handoff` 持久化至 `threads.json` 与 `handoff.json` 并启动首轮执行，批准后执行失败经 `util.notify(..., vim.log.levels.WARN)` 提示用户。

### 本节未覆盖（由对应任务定稿并回写）

无（全部已由对应任务定稿并回写）。

## 状态、所有权、并发、失败与恢复语义

- **所有权**：run 归 subagents 域；Thread 记录（含 `run_id`、`parent_id`/`parent_ids`/`entry_lineage`）归 thread 域；评论状态归 comments 域；**`queue.system` 项归 thread 域，只经 `enqueue_system` 写入**（写入方是 thread 域的事件订阅，subagents / background 只发事件）；client 的命令写入方在 run 活跃期间唯一（thread 域门控）；ReviewRun / Finding 归 review 域；后台任务归 background 域；PR 编排归 `pide.pr` 域（rank 50），L4 只注册入口并调门面。
- **并发**：`max_concurrency` 控同时活跃 run；`max_depth` 控递归；`max_spawns_per_thread` 控单父 thread 派发总量；预算按 run 独立；B3-3 独占检查覆盖 background + subagents + 同 workspace 其他活跃 thread + 用户编辑与外部进程变化。
- **持久化**：run 完整记录在执行 workspace 的 `.pide/runs.json`（含 `source_workspace_id` / `execution_workspace_id` / `parent_thread_id` / pid / pgid / host / 启动标识 / 去重键 / 结果 / 证据路径），父 workspace 只写索引条目（D32）；子会话与 thread session 同级（D7）；ReviewRun / Finding 持久化在 `<ws>/.pide/reviews.json`（D34）；background 任务记录在 `<ws>/.pide/background.json`（B3-6）；只读 workspace 拒绝写入。
- **恢复**：重启后从 `.pide/` 恢复 thread、run 与 background 记录并对账（分层恢复与遗留进程标注见 D31）；子 thread 与 run 记录按 `run_id` 互指，缺一侧按 D32 补记。
- **失败**：spawn 失败 → `failed`；adopt 失败 → stop + 回收 + `failed`；父 thread 缺失 → `orphaned`（事件仍发出，thread 域不投递）；provider 不可用 → 回退 native 并提示；投递幂等（去重键，system lane 单独去重）；RPC 已接受但持久化前崩溃按 B0-2 结论去重。

## 测试与验收

- 新增 `tests/test_subagents.lua`（provider 契约、状态机与 `budget_summarizing`、各预算阈值触顶 steer-then-abort 与总结超时、delta 计量、事件→`queue.system` 回传与去重、adopt 与状态映射、双记录对账、只读 workspace、硬限制、client 多播订阅）；新增 `tests/test_background.lua`（启停、日志边界、精确停止、重启恢复、Shelf 切页）；新增 `tests/test_plans.lua`（模型约束、plan patch 校验与 CAS、delegated 项、步骤执行记录、分步提交归属证明与拒绝路径）；新增 `tests/test_pr.lua`（mock `gh`：未推送分支、base 冲突、dirty tree、`gh` 失败、compare URL 兜底、body 结构与媒体引用）；扩展 `tests/test_merge.lua`（`MergeSourceRef`、公共前缀分组、落地方式记录、多谱系组、冲突呈现、纳入/排除记录）、`tests/test_thread.lua`（历史节点 fork、非活跃 thread 历史展开、clone、system 队列消费、崩溃恢复对账）、`tests/test_comment_dock.lua`（子代理目标、逐条 fan-out、跨 workspace 映射、finding 追问与撤回保留原文）、`tests/test_agent.lua`（新增 transport 方法）、`tests/test_review.lua`（ref↔ref diff 范围与锚点、ReviewRun/Finding 持久化与恢复、增量复审）、`tests/test_workspace.lua`（生命周期、上下文交接、归档前展示、side workspace 授权）、`tests/test_thread_view.lua`（用量 winbar、prompt 附件随队列撤回回填）。
- `tests/mock_pi.py` 新增 `fork`（校验 `role="user"` 并按 `position="before"` 分叉）、`clone`（返回 `{ cancelled }` 并在切换后经 `get_state` 返回新 `sessionId`/`sessionFile`）、`get_tree`、`get_session_stats`、`get_available_thinking_levels`、`get_commands`、`extension_ui_response` 单向消费、`clear_queue`（仅返回文本数组）、不透明 entry-id 寻址（8 位 hex / UUID）、`images` 附件分支，以及第二个长驻 session/进程（按 B0-4 实测，不模拟 stdio 断开后继续写 session）。
- `tests/arch_guard.lua` 自测同步 rank 断言与新域条目；`lua/pide/init.lua` 注册顺序按 D28；`make check` 与 `make test` 全绿；windows-latest 保持必需。
- **真实 Pi 验收（mock 单测之外）**：子代理结果回传与父 thread 消费、预算触顶总结、run ⇄ 子 Thread adopt 与 transcript、跨 worktree fan-out 与审查闭环、崩溃后遗留进程的识别与处理、完整 PR 工作流（含 push 与 compare URL 兜底）。这些不能只靠 mock 判定。
- 验收对齐 PRD 16.2/16.3/16.4：逐条 fan-out 每条评论一个独立子 Thread；Merge 同 Project ≥2 来源、公共前缀只继承一次、源历史不变；后台结果在父 agent 下一步投递且不受 `Clear queue` 影响；子代理触顶先总结再终止；不安全时不自动提交；并行 Agent 默认在独立 worktree 中运行；Plan 评论的 `.pide/plans/` 路径与内容 hash 正确。

## 风险与待验证

- B0-2 已定稿（见 `### B0-2 system 投递协议`）：Pi 1.8.0 RPC 无静默注入能力，采用宿主侧出站轮次折叠；`running` 态无待发排队或新用户交互时 system 项在下一条出站用户轮次送达。
- **RPC 子代理不具备宿主退出后存活能力**：已由 B0-4 确认并按 D31 收窄为只读恢复（与文件重定向后台命令 B3-6 分层处理）。
- 未来升级 Pi 主版本可能改变 RPC、JSONL 或 CLI flags 行为契约，升级时需复测对应探针。
- ref↔ref 锚点模型（D34）会改动评论 schema 与序列化；与既有重定位逻辑（`comments/relocate.lua`）的兼容性需在 B2-8 验证。
- 多个谱系组只有一组能物理 fork（D33）；`primary_lineage` 默认按 `common_prefix_length` 降序 → `#sources` 降序 → `first_source_index` 升序选出，其余组通过结构化引用或 Handoff 纳入。
- prompt 附件（images[]）在 TUI 下的选图/编码成本未知，按 D30 允许降级。
- pi-subagents adapter 留后续；其控制通道（`control/` 目录、intercom）协议未核实。
- Windows 行为（新进程监管、路径、信号、Job Object）需在 windows-latest 上验证。

## 交接说明

1. 顺序：B0 四项前置工作均已完成；随后 B1 → B2 → B3 依次推进。每段合入后 `make test` 与 `make check` 必须全绿。
2. B0-4 已完成（见文末结论），历史 Fork 采用离线 JSONL 截断退路且三条硬指标全部满足，B1-3 无需下调验收；下游按 B0-4 契约直接实施。
3. B2-0 之前不要把 `subagents` / `background` 写入 `DOMAINS`（closed 检查会要求 `init.lua`），B3-4 之前不要写入 `pr`；B2-0 必须同时交付 background 的只读查询，否则 B3-3/B3-5 无法验收。
4. 新域注册顺序按 D28（`ensure_registered()` 依赖顺序 + `arch_guard` 的 `DOMAINS`/`DOMAIN_RANK`/`KNOWN_MODULES`）；transport 下沉后同步 AGENTS.md 的架构说明。
5. 不要做的事：不引入 ACP 后端；不新增除 `p` 以外的 leader 键；不自动 `git add -A`；不让 agent 直接执行 push；不在主 thread 进程上禁用用户扩展或 skills、不注入 pide 自有 extension；**不让 subagents / background 直接写 thread 状态或 require `pide.thread`**；不在 transport 事件分发明确前让 run 监管器与 Thread Runtime 争抢同一个 client；不把阶段二能力继续堆进 `review/session.lua`、`thread/runtime.lua`、`comments/state.lua`、`merge/wizard.lua`。
6. 每完成一个任务编号，更新对应 issue 状态；实现与本文件冲突时以本文件的设计决定为准，确需偏离先回写本文件再改代码。
7. 跨域 schema 与 API 以「跨域接口契约」一节为准（任务包、`runs.json` / `runs-index.json` / `reviews.json` / `background.json` / plan、subagents / background / thread / pr 门面、`enqueue_system`、Ex 命令与键位）；该节标注「定稿：<任务>」的机制由对应任务确定后回写本文件。

## 文档同步清单

按 AGENTS.md「改代码时同步更新所有受影响文档」，阶段二必须同步：

- **AGENTS.md**：架构说明——L0 新增 `transport_pi`；thread 依赖 subagents 与 background；`pide.pr` 为 rank 50 封闭域（与 L4 同层）；新增子模块边界。
- **doc/prd.md**：§14.3（Shelf 新增 Background 页）、§14.6（leader 键位边界，11 项 / `s`+`S` 合并口径 10 项）、§6.2（Plan 评论内容 hash；reviewer finding 的 `sent` + `pending` 语义）、§7.1（ref↔ref diff 范围）、§8.4（Common-prefix 落地方式与 primary lineage）、§9.2（子代理即子 Thread、后台命令记录位置）、§4.3（side workspace 授权）。
- **doc/ui.html**（仅同步与实现不一致的表述，不照搬原型内容）：键位数量表述、Shelf 固定为 Queue、ACP backend 的 Phase 2 标注、`s` 入口与历史节点 Fork 的阶段标注、Plan doc 评论标注。
- **README.md** 与 **doc/pide.txt**：新增配置项（`subagents.*`、`background.*`、`plans.auto_commit`）、新增 Ex 命令（`:PidePlanReview`、reviewer 发起、PR 创建、workspace 操作）、新增键位（`<leader>ap`、各 buffer-local 键）、恢复与退出告知行为。
- **lua/pide/keys.lua** 头部注释与实际条目数对齐。

## Spike 与前置语义结论

### B0-4 Pi 能力面统一 spike 结论

验证基线：Pi `1.8.0`（`@earendil-works/pi-coding-agent`），以真实 `pi --mode rpc` 探针核实行为契约。

#### 能力判定总表

| 能力面 | 判定 | 核心实测事实 |
| --- | --- | --- |
| 历史节点 Fork | **需退路** | RPC `fork{entryId}` 写死 `position="before"`，仅接受 `role="user"` 条目（非 user 条目报 `Invalid entry ID for forking`）且在 `entryId` 之前分叉（`targetLeafId=entry.parentId`）；`clone` 仅在当前 leaf 分叉并切换调用进程，空会话报错；`clone`+`fork` 会遗留孤儿 clone 文件且仍无法在非 user 节点分叉；`--fork` 仅复制全量会话到当前 leaf。**采用 D11 既定退路「离线截断源 session JSONL 构造新 session」**，三条硬指标全部通过，**不触发 D11 阶段二验收下调**。 |
| `clone` RPC | **需退路** | 返回 `{ cancelled: boolean }`（不含新 `sessionId`/`sessionFile`，须紧跟 `get_state`）；**会将当前 RPC 进程切换到新 session**；未落盘/空会话报错 `This session has not been saved yet...`。不适合在源 thread 活进程上直接调用；独立派生须用离线构造或独立进程 `--fork`。 |
| `get_tree` RPC | **可用** | 返回 `{ tree: SessionTreeNode[], leafId: string\|null }`；节点含 `{ entry, children, label?, labelTimestamp? }`，`children` 按时间升序，孤立节点归入根数组；`label` 既作为树节点存在也聚合到目标节点 `label`/`labelTimestamp`。`entry.id` 为 8 位 hex（冲突回退 UUID），须按不透明字符串处理。 |
| `get_entries` RPC | **可用** | 返回 `{ entries: SessionEntry[], leafId: string\|null }`；`since` 不存在返回 `success=false, error="Entry not found: ..."`。注意其返回跨全部分支的按写入顺序展平列表，**不是**当前叶节点路径；分支/谱系遍历须按 `parentId` 从目标 leaf 逆向回溯。 |
| `get_session_stats` RPC | **可用** | 返回 `{ sessionFile, sessionId, userMessages, assistantMessages, toolCalls, toolResults, totalMessages, tokens: { input, output, cacheRead, cacheWrite, total }, cost, contextUsage?: { tokens: number\|null, contextWindow: number, percent: number\|null } }`。聚合全部条目（含已 compact 历史、`usage`/`compaction`/`branch_summary`/`toolResult`）；fork/截断后的子 session 打开即可采样历史基线做 delta 计量。刚 compact 且尚无新 assistant 回复时 `contextUsage.tokens` 与 `percent` 为 `null`。 |
| `get_commands` RPC（检测 `pi-subagents`） | **需退路** | 返回 `{ commands: [{ name, description?, source: "extension"\|"prompt"\|"skill", sourceInfo }] }`，**不含工具列表**。默认配置下可检出 `pi-subagents` 注册的扩展命令（`source="extension"`，`sourceInfo.source="npm:pi-subagents"` 或 `sourceInfo.path` 含 `pi-subagents`，如 `subagents`/`subagents-doctor`/`subagents-stop`/`subagents-fleet`），但若用户关闭 `enableSlashCommands` 或处于 `PI_SUBAGENT_CHILD=1` 环境则为空。须结合静态配置与运行时工具层三层检测（见下方实测协议细则）。 |
| `get_available_thinking_levels` RPC | **可用** | 返回 `{ levels: ThinkingLevel[] }`，按当前模型 `thinkingLevelMap` 动态过滤 7 级 `["off","minimal","low","medium","high","xhigh","max"]`：支持 `max` 的模型含 `max`，不支持的模型自动省略对应档位，非推理模型返回 `["off"]`，无模型时返回全量 7 级。切换模型后须重新拉取。 |
| 工具隔离 flags（`-xt` vs `-ne`+`-e`） | **需退路** | **单用 `--exclude-tools`/`-xt` 不足以隔离 `pi-subagents`**：`pi-subagents` 0.90.0 除 `subagent`/`contact_supervisor`/`subagent_supervisor` 外还注册非 `subagent*` 前缀且可改名的工具（默认 `bg_wait`），且 `-xt` 不禁用其 19 个斜杠命令、`before_agent_start` 钩子与后台 watcher。**采用 `-ne`（可选显式 `-e <path>` / `-e builtin:mcp` 白名单）为主、`--tools`/`--exclude-tools` 为辅**：`-ne` 彻底阻断发现扩展与内置扩展，保留内建工具（`read`/`bash`/`edit`/`write`）与 skills。 |
| Prompt `images[]` 附件 | **可用** | `prompt`/`steer`/`follow_up` 均接受 `images: [{ type="image", data="<纯base64>", mimeType }]`。原生支持 `image/png`、`image/jpeg`（含 `image/jpg`）、`image/gif`、`image/webp`，其他格式尝试转 PNG。默认自动缩放（`maxWidth=2000`、`maxHeight=2000`、`maxBytes=4.5 MiB base64 (4,718,592 B)`、`jpegQuality=80`，或取模型 `inputLimits.images.resize`）；转换/压限失败不报 RPC 错，而是静默省略并向文本追加 `[Image omitted: ...]`。归一化后的 base64 **内联存于 session JSONL**；**`clear_queue` 仅返回文本数组（不含 `images`）**，撤回回填须由 pide 本地持久化附件元数据。 |
| 崩溃恢复前提（stdio 断开后继续写 session） | **Pi 侧缺口** | `pi --mode rpc` 在 **stdin EOF** 时立即执行 `shutdown()` → `session.abort()` + 杀追踪子进程 → `exit(0)`（运行中 bash 被杀，JSONL 写中止记录）；在 **stdout EPIPE** 时直接 `process.exit(1)`（不跑 `dispose()`，JSONL 仅保留到上一条已落盘消息）；宿主 `SIGKILL` 即使对 POSIX detached 子进程也会因管道立即关闭而终止 Pi。按 D31，RPC 子代理在宿主退出/崩溃后无法继续跑完 in-flight turn，重启恢复为只读历史并标「未完成」（仍保留 `pid`/`pgid`/`host`/`start_token` 探测以处理退出卡死残留进程）；文件重定向 stdio 的后台命令（B3-6）不受此缺口影响，POSIX 下正常存活。 |
| `extension_ui_request` / `extension_ui_response` 协议 | **可用** | 9 个方法严格分两类：**阻塞对话框 4 个**（`select`/`confirm`/`input`/`editor`）须回 `extension_ui_response`（有 `timeout` 时 Pi 到期自动取消，`editor` 无 `timeout`）；**单向通知 5 个**（`notify`/`setStatus`/`setWidget`/`setTitle`/`set_editor_text`）不期望应答、不得置 `needs_input`。`extension_ui_response` 是**无回执的单向 stdin JSONL 帧**（Pi 不发 `type="response"`）。 |
| 结构化 plan patch 输出可靠性（D18，无扩展） | **可用** | 无需自定义 Pi extension 或改写系统提示词：在 prompt 中附 `[Plan rev=N]` 快照与单行 `pide-plan-patch` 围栏 JSON 协议，跨模型覆盖建计划、增量更新+loose、多 op、CAS 冲突重试与普通问答不误报场景共 12 轮验证 **12/12 通过**，零误报。 |

#### 历史节点 Fork 三条硬指标判定（D11）

以离线 JSONL 截断方案（对照 `SessionManager.createBranchedSession`）在真实 Pi 1.8.0 上验证任意历史节点（含 `assistant` 节点与 `user` 节点）：

1. **子 session 独立文件**：**通过**。在 `<ws>/.pide/sessions/` 生成独立 `<timestamp>_<new-uuid>.jsonl`，头行写入 `{"type":"session","version":3,"id":"<new-uuid>","timestamp":"...","cwd":"<ws>","parentSession":"<source_session_file>"}`。
2. **源 session 逐字节不变**：**通过**。子 session 构造、打开及继续多轮对话前后，源 session 文件 SHA-256 逐字节一致。
3. **子 thread 可独立继续对话且 lineage 记到 `entry_id`**：**通过**。Pi `--session <child_file>` 启动后 `sessionId` 为新 UUID、`leafId == target_entry_id`，新对话仅能回忆截断点之前上下文且只追加写子文件，`get_session_stats` 立即反映截断点的准确历史基线。

结论：历史节点 Fork 判定为 **需退路（离线 JSONL 截断）**，三条硬指标全部满足，阶段二验收无需下调。

#### 实测协议细则

下列细则补充总表与各任务条目未展开的实测协议细节（其余需求与验收见对应任务及「跨域接口契约」）：

- **离线 JSONL 截断步骤（B1-3 / B1-4）**：读源 `session_file`，按 `parentId` 从目标 `entry_id`（或 `cutoff_entry_id`）回溯至 `parentId == null`；过滤路径中 `type == "label"` 条目并重链后续 `parentId`（若 `compaction.firstKeptEntryId` 指向被过滤的 label，重映射到其后首个保留条目）；将指向保留路径内条目的最新 label 补写到文件末尾；写入新 v3 `SessionHeader`（新 UUID、`parentSession` 指向源文件）。当前节点 fork 可继续用 `--fork` 或统一走本截断器。
- **单向帧与自动应答 payload（B1-1 / B2-7）**：`client:notify(payload)` 与 `client:extension_ui_response(id, reply)` 直接写 stdin JSONL；`reply` 形状为 `{ value = string }`、`{ confirmed = boolean }` 或 `{ cancelled = true }`。非交互子代理对 4 类阻塞对话框默认回 `{ cancelled = true }`（`confirm` 得 `false`，其余得 `undefined`），仅不可逆高危确认转 `needs_input`。
- **用量空值占位（B1-5）**：`get_session_stats` 的 `contextUsage == nil` 或 `percent == nil` 时在 winbar 显示占位（如 `ctx --`）。
- **图片附件本地持久化与渲染（B1-7）**：发送前校验 `model.input` 含 `"image"`；`thread.queue` 只存附件路径/元信息（不存大段 base64，发送时编码或按哈希缓存），撤回时与 `refs` 一并回填；transcript 与离线解析对内联 `type == "image"` 块仅渲染占位摘要。
- **工具隔离纵深防御（B2-1 / B2-8）**：显式放行用户扩展时叠加 `--exclude-tools subagent*,contact_supervisor,structured_output,bg_wait`；B2-8 reviewer 默认 `-ne` 配只读工具集（如 `--tools read,grep,find,ls`，按配置放行只读 bash）。
- **`pi-subagents` 静/运行时探测路径（B2-6）**：静态层查 `pi list` 及 `~/.pi/agent/settings.json`、`<ws>/.pi/settings.json` 的 `packages`/`extensions`；运行时层查 `get_entries`/JSONL 首条 `role == "system"` 的 `toolsAdded`（含 `subagent`/`subagent_supervisor`/`bg_wait`）并监听 `tool_execution_start`（`toolName == "subagent"`）。
- **结构化围栏输出与解析边界（B3-0 / B2-8）**：B3-0 在 turn 结束提取 `pide-plan-patch` 围栏块——0 块为无变更，>1 块、JSON 解析失败、缺 `expected_revision`/`ops` 或违反 §8 约束时整批拒绝并写 `queue.system`（`kind = "plan_conflict"` 或 `"notice"`），不自动触发重试 turn。B2-8 建议沿用 B3-0 的严格围栏 JSON 解析模式，最终输出通道、解析失败处理与 `severity` 仍由 B2-8 定稿并回写 §7。

### B0-3 跨 Workspace fan-out 语义

纯语义模块位于 `lua/pide/comments/fanout.lua`，经 `require("pide.comments").fanout` 暴露。**交付边界**：B0-3 交付跨 workspace 语义契约与纯映射/隔离策略/审查闭环 API（不改写 `comments/state.lua`、`comments/dispatch.lua` 或 `comments/dock.lua`）；B2-7b（`#160`）负责将该 API 接到实时 `comments/subagent.lua`（跨 workspace 目标解析、隔离策略判定、闭环元数据落盘）与 `comments/dock.lua`（状态错位提示、`<CR>` 执行 worktree 跳转与回退、`t` 子 thread 跳转）。

#### 1. 三方 Workspace 关系语义表

| 角色 | 标识字段 | 所有权与职责 | 与 D32 的关系 |
| --- | --- | --- | --- |
| `source_workspace` | `source_workspace_id` | 评论原始归属 workspace；持有 `C-<id>`、原始快照与 `.pide/comments.json` | 同 `project_id` 约束的基准侧；父 workspace 仅写 `runs-index.json` 索引 |
| `execution_workspace` | `execution_workspace_id` | 子代理实际运行与修改代码的 workspace（同 workspace 或同 `project_id` 的 Managed worktree） | 持有完整 `runs.json`、子 thread 记录与 Pi session 文件 |
| `reply_target_workspace` | `reply_target_workspace_id` | **恒等于 `source_workspace`**；子代理回复始终回写源评论，保持 `C-<id>` 唯一身份与消息追加历史 | 与 `execution_workspace` 不同时构成 `cross_workspace = true` |

- **同 Project 守卫**：跨 workspace 时要求两侧均具备非空 `project_id` 且 `source_workspace.project_id == execution_workspace.project_id`（任一缺失或不等均拒绝 `cross_project_workspace`），保证共享 Git 对象库（`git-common-dir`）与相对路径空间。
- **归属守卫**：若评论携带 `workspace_id`，必须等于 `source_workspace.id`（拒绝 `comment_workspace_mismatch`）。

#### 2. 路径、`base_ref` 与锚点映射规则

- **POSIX 相对路径归一化（`normalize_relative_path`）**：
  - 统一 `\` → `/`，消除 `.`、重复 `/` 与内部可回退的 `..`（如 `src/nested/../app.lua` → `src/app.lua`）。
  - 若传入绝对路径（POSIX `/`、Windows `X:/`、UNC `//host/share`），仅当严格落在 `source_workspace.root` 内时剥离根路径得到相对路径；否则拒绝。
  - 拒绝一切越界或非法路径：`..` 越过根、`source_workspace.root` 外部绝对路径（`path_escape`），以及空串、NUL 字节、根自身（`.` / `./` / root）、尾部 `/` 目录路径、Windows 盘符相对路径 `C:foo`（`invalid_path`）。
  - 映射目标路径：`source_abs_path = join(source_root, relative_path)`、`execution_abs_path = join(execution_root, relative_path)`。
- **`base_ref` 保留与映射**：
  - 符号引用 `"HEAD"` 不视为固定引用（不同 worktree 的 `HEAD` 各自独立）。
  - `side == "base"`：必须携带固定 commit SHA `comment.base_ref`（缺失或 `"HEAD"` 拒绝 `unpinned_base_ref`），跨 workspace 原样保留（共享 Git 对象库，`base_ref_source = "comment"`）。
  - `side == "modified"`：优先保留评论固定 `base_ref`，否则依次回退到 `execution_workspace.base_ref`、`source_workspace.base_ref` 或 `nil`。
  - `base_ref_diverged`（同时适用于 `base` 与 `modified` 两侧）：当且仅当 `mapped_base_ref` 与 `execution_workspace.base_ref` 均为固定引用（非 `nil`、非 `"HEAD"`）且二者不等时为 `true`，供调用方感知基线差异。
- **锚点映射（`map_comment`）**：
  - **同 workspace**：`anchor_strategy = "direct"`，直接保留 `range` / `anchor` / `basis`。
  - **跨 workspace · `side == "base"`**：锚定到不可变 Git blob，`anchor_strategy = "pinned_base_ref"`（`anchor = "anchored"`）；若 `base_unreadable = true` 则标 `base_unreadable` / `outdated`。
  - **跨 workspace · `side == "modified"`**：
    - 已提供执行工作区文件内容 `execution_lines`：复用 `comments/relocate.lua` 的 `relocate_comment`（单次 hunk 偏移 + sha256 quote 校验），`anchor_strategy = "relocated"`，产出 `anchored` / `moved` / `outdated`。
    - 目标文件在执行 worktree 不存在（`execution_file_missing = true`）：`anchor_strategy = "missing_in_execution"`、`anchor = "outdated"`，保留不可变 `snapshot`（仍可凭引用片段派发）。
    - 尚未物化 worktree（规划阶段未提供 `execution_lines`）：`anchor_strategy = "provisional"`，置 `needs_relocation = (anchor ~= "outdated")`，提示 B2-7/B2-10 在 worktree 创建后复检。

#### 3. 未提交 / 脏 Buffer / 未跟踪文件的 Worktree 隔离策略

结论：**采用确定性禁用隔离（fail-closed）策略，不做自动 patch replay**。Managed worktree 从 `HEAD` 检出，不包含未保存 buffer、未跟踪文件或未提交改动；在并行 fan-out 下向多个 worktree 重放未提交补丁会复制 WIP 状态、遗漏跨文件未提交依赖与未保存 buffer，并在合回源工作区时制造三方冲突。

| 请求模式 | 源文件状态（按优先级判定） | `decision` | `effective_mode` | `reason_code` | 约束与处理 |
| --- | --- | --- | --- | --- | --- |
| `worktree`（默认） | 干净已跟踪文件 | `use_worktree` | `worktree` | `nil` | 允许独立 worktree 隔离，`shared_file_warning = false` |
| `worktree` | 存在未保存 Neovim buffer 修改（`dirty_buffer`） | `disable_isolation` | `current` | `unsaved_dirty_buffer` | 降级当前 workspace + 附共享文件约束；提示先保存/提交再隔离 |
| `worktree` | 文件未跟踪或仅 workspace 本地存在（`untracked`，含 `.pide/plans/*`） | `disable_isolation` | `current` | `untracked_file` | 降级当前 workspace + 附共享文件约束；提示先提交再隔离 |
| `worktree` | 已跟踪文件存在未提交改动（`uncommitted`） | `disable_isolation` | `current` | `uncommitted_changes` | 降级当前 workspace + 附共享文件约束；提示先提交再隔离 |
| `current`（显式） | 任意 | `use_current` | `current` | `explicit_current_workspace` | 按 D17 在任务包附共享文件风险与「不要触碰未提及文件」约束（`downgraded = false`） |

- **批次优先级**：单条 fan-out 按评论独立判定；合并批次只要任一评论命中阻塞条件即整体 `disable_isolation`，主因按 `unsaved_dirty_buffer > untracked_file > uncommitted_changes` 选取，并在 `blockers[]` 中完整保留每条阻塞评论的 `comment_id`、`file`、`code` 与 `reason`。

#### 4. 回复回写后的审查闭环（`build_review_closure`）

子代理在 `execution_workspace`（worktree B）完成修改并将 `[C-<id>]` 回复写回 `reply_target_workspace`（source workspace A）后，A 中的代码仍为修改前状态。为避免回复与代码状态无声错位，回写元数据必须携带审查闭环结构：

- **同 workspace（`cross_workspace = false`）**：`code_state_diverged = false`、`notice = nil`、`primary_jump = "source_file"`；`jump_targets.source_file` 指向源位置，`jump_targets.child_thread`（若有子 thread）提供 `t` 跳转。
- **跨 workspace（`cross_workspace = true`）**：
  - `code_state_diverged = true`，附结构化告警 `notice = { level = "warn", code, summary, hint }`，供源 Dock、评论浮窗与通知明确提示改动位于执行 worktree B 而非当前源 workspace A。
  - 执行 worktree B 可用（`opts.execution_available ~= false`）：`notice.code = "cross_workspace_edits"`，`primary_jump = "execution_file"`，源 Dock `<CR>` 默认跳转到 `jump_targets.execution_file`（`workspace_id`、`workspace_name`、`branch`、`file`、`abs_path`、`line`、`end_line`、`anchor`），直接查看 B 中已修改文件。
  - 执行 worktree B 不可用（如已归档/移除，调用方传入 `opts.execution_available == false`）：`notice.code = "execution_workspace_unavailable"`，`primary_jump` 回退为 `"source_file"` 且 `jump_targets.execution_file = nil`，提示已回退到源 workspace 文件。
  - `jump_targets.child_thread = { kind = "child_thread", key = "t", thread_id, workspace_id, run_id }`：当 `child_thread_id` 非空时提供按 `t` 进入执行 worktree B 中子 Thread 审查完整 transcript 与证据；当 `child_thread_id == nil` 时 `jump_targets.child_thread = nil` 且 `notice.hint` 省略 ``press `t` to inspect child thread`` 提示。
  - 确认解决（`r`）仍作用于 `reply_target_workspace` A 的评论记录，由用户在 B 中核对改动后决定。
- **持久化字段（`<source_ws>/.pide/comments.json`，由 B2-7b `#160` 接入 `comments/store.lua`）**：
  - `PideComment` 新增可选 `review_closure` 持久化元数据（或同语义字段：`execution_workspace_id`、`execution_file`、`execution_range = { start_line, end_line }`、`child_thread_id`、`run_id`、`reply_turn_ref`），在跨 workspace 子代理回复落库时写入，后续同/跨 workspace 派发时覆盖更新；重启恢复后源 Dock 据此检测执行 worktree 存活状态（决定 `opts.execution_available`）并重建 `build_review_closure` 告警与 `<CR>`/`t` 跳转目标。

### B0-2 system 投递协议

#### Pi 1.8.0 实证结果

基于 Pi 1.8.0（`docs/rpc-commands.md`、`docs/session-format.md`、`docs/message-types.md` 及真实 `pi --mode rpc` 探测）：

- **无静默注入 RPC**：RPC 模式命令集不存在不触发模型调用的上下文注入命令（`send_custom_message`、`append_entry`、`append_message`、`notify`、`system_message` 均返回 `Unknown command`）。`session.sendCustomMessage({ triggerTurn: false / deliverAs: "nextTurn" })` 仅限 SDK 与 Extension，受全局不变量 2 限制不得向主 thread 注入 pide 自有 extension。
- **`bash` RPC 不适用**：会执行真实 shell 并写入 `role = "bashExecution"`（转成 `Ran \`...\``），不可用于结构化系统通知。
- **直接用 `steer` / `follow_up` 推送 system 项违反三项不变量**：
  1. `clear_queue` 会无差别清空 Pi 内存中的全部 `steering` 与 `followUp` 队列，导致用户侧撤回（`resync_client`）、`stop`、`interrupt`、`compact` 清除 system 项；
  2. `follow_up`（空闲态或运行态）以及运行态 `steer`（即使当前 turn 无工具调用）都会额外触发一次 LLM 调用，违反 D6「写入不触发模型调用」；
  3. 空闲态 `steer` / `follow_up` 仅驻留内存、不写 `session.jsonl`（`get_entries` 不含该消息），进程退出即丢失。
- **消息角色与落盘时机**：`prompt`、`steer`、`follow_up` 均写入 `SessionMessageEntry`（`message.role = "user"`，`content = [{ type = "text", text = ... }]`）。Pi 在 `message_end`（`role = "user"`）时同步将消息追加并落盘到 `session.jsonl`（首轮即建文件，随后立即 `abort` 亦已落盘）；`role = "system"` 专用于 Pi 内部系统提示词与工具增量补丁，`role = "custom"` 仅限 extension。
- **斜杠命令处理**：`prompt` 收到以 `/` 开头的文本时优先匹配 extension 命令（返回 `disposition = "handled"`，不启轮次、不落盘）以及 `/skill:`、`/template` 展开。

#### 1. 投递 RPC、折叠信封与消息角色

- **投递 RPC 与角色**：复用既有非斜杠出站用户轮次 RPC（非流式态 `prompt`，运行态排队 `steer` / `follow_up`），以 `role = "user"` 写入 `SessionMessageEntry`；不引入独立 system RPC。
- **折叠信封**：发送非斜杠用户消息前，按 `th.queue.system` 插入序（FIFO）收集全部 `delivered ~= true` 且尚未挂载到 `in_flight_system_ids`（`Runtime` 上的纯运行期字段，不持久化，与 `Runtime.in_flight_prompt_text`（`runtime.lua:444`）对齐，**仅**用于 `Runtime:start_prompt` 的未排队直发轮次；排队用户项仅通过各自的 `item.folded_system_ids` 追踪已挂载 ID，不写入 `in_flight_system_ids`；在匹配 `message_end`、`abort`、RPC 失败、`disposition = "handled"` 及 `client.on_exit` 时清空）或更高执行优先级待发用户项 `folded_system_ids` 的条目，生成如下信封并置于 `wire_text` 起始处（顺序：信封 → 未注入的 `handoff_context` → 用户正文）：

```text
<pide-system-updates version="1">
pide-system-keys: ["<dedupe_key_1>","<dedupe_key_2>"]
[<kind> | <source.domain>:<source_id> | id=<item.id> | partial=<true|false>]
<item.text>
Evidence:
- <evidence[1]>
</pide-system-updates>

<handoff_context (if not yet injected), followed by \n\n---\n\n>
<user_text>
```

- **信封格式约束**：
  - 第 2 行 `pide-system-keys: <JSON 数组>` 由 `vim.json.encode` 生成单行字符串数组，锚定于消息字节 0（Lua 匹配模式 `^<pide%-system%-updates version="1">\npide%-system%-keys: ([^\n]+)\n`）；
  - `<source_id>` 取 `source.run_id or source.task_id or source.thread_id or "-"`；`partial` 仅在非 `nil` 时输出；`Evidence:` 仅在 `#evidence > 0` 时输出；
  - `item.text` 中若含字面 `</pide-system-updates>`，转义为 `<\/pide-system-updates>`；崩溃对账仅解析锚定的第 2 行 JSON 数组，不扫描正文。
- **斜杠命令守卫**：用户输入匹配 `^/` 时不折叠 `queue.system`，保留未投递项至下一次普通轮次。
- **用户队列隔离与优先级重折**：`steer` / `follow_up` 队列项保持 `item.text` 为原始用户输入（撤回回填 `composer_draft` 不含信封），独立保存 `item.wire_text`（供 `pop_matching` 与 `message_end` 精确匹配）与 `item.folded_system_ids`。以下四种情形调用 `resync_client` 清空 Pi 队列，先剥离所有待发用户项上既有的 `folded_system_ids` 与信封（将 `wire_text` 还原为原始 `item.text`），再将尚未挂载到 `in_flight_system_ids` 的未投递 `queue.system` 项按执行优先级（`steering` 先于 `follow_up`，同 lane 按 FIFO）重新折叠进最高优先级待发非斜杠用户项的 `wire_text` 与 `folded_system_ids` 后重放：
  1. `withdraw_queue_item` 撤回排队项；
  2. `follow_up` 已有条目持有 `folded_system_ids` 时新入队非斜杠 `steer`（确保优先执行的 `steer` 作为 Agent 的下一步始终先收到待投递 system 项）；
  3. 父 thread 处于 `running` 态且 Pi 队列中**已存在**待发非斜杠用户项（`steering` / `follow_up`）时 `enqueue_system` 新入队未投递项（重写既有排队项不新增轮次、不触发额外模型调用，既符合 D6 又保证 Agent 在下一步即收到该更新）；
  4. `extension_ui_response` 使父 thread 从 `needs_input` 恢复 `running`，且同时存在未挂载的未投递 `queue.system` 项与既有待发非斜杠用户项（`steering` / `follow_up`）时（确保 `needs_input` 期间入队的 system 更新随既有排队项送达 Pi）。
  `stop` / `interrupt` / `compact` 的 `drain_user_queues` 不触碰 `queue.system`。
- **`needs_input` 用户覆写路径（`thread.send`）**：`thread.send` 在 `needs_input` 下调用 `rt:abort(false)` 会保留 `th.queue` 与 Pi 内存队列并转 `idle` 再执行 `start_prompt`。当 `th.queue` 中存在既有待发用户项时，须先剥离排队项上过期的 `folded_system_ids` / `wire_text` 并清空 Pi 侧旧队列（防止旧信封在重放前被消费），随后 `start_prompt`（非斜杠时）作为最高优先级轮次将全部未投递 `queue.system` 项挂载到 `in_flight_system_ids`，并在进入 `running`（`pi_streaming = true`）后调用 `resync_client`（排除 `in_flight_system_ids` 中的条目，仅对剩余未挂载项重折并重放队列至 Pi），确保 system 项绝不重复投递；若 `start_prompt` 失败或返回 `disposition = "handled"`，则 `in_flight_system_ids` 清空且排队项维持干净的 `item.text`。

#### 2. 父 Thread 各状态下的行为

`thread.enqueue_system` 在所有状态下均**不触发模型调用轮次**——写 `th.queue.system`（`delivered = false`）、同步持久化 `threads.json` 并发出队列变更事件，永不调用 `ensure_client` 或 `prompt`，不改变 `th.status`（只读 workspace 返回 `nil, "read_only"`；父 thread 不存在返回 `nil, "unknown thread"`，见 D9）。当不存在需要重折的既有排队用户项时为**零 RPC**；仅当父 thread 处于 `running` 态且 Pi 队列中已有待发非斜杠用户项时，调用 `resync_client` 重折并重放既有队列（仅改写已排队项，不新增模型调用）。差异仅在投递时机：

| 父 Thread 状态 | 投递时机 |
| --- | --- |
| `idle`（含 `unread` / `interrupted`） | 下一次普通 `prompt`（`Runtime:start_prompt`）折叠投递 |
| `running` | 若 Pi 队列中**已有**待发非斜杠 `steer` / `follow_up`，`enqueue_system` 立即调用 `resync_client` 将新项重折进最高优先级排队项；若后续运行期间用户显式发非斜杠 `steer` / `follow_up`，按 §1 优先级规则折叠进 `wire_text`；若运行期间无任何非斜杠排队用户项，则保留至运行结束后由下一次普通 `prompt` 折叠投递 |
| `needs_input` | 不取消 `pending_ui_request`（期间 `enqueue_system` 零 RPC）；用户应答 `extension_ui_response` 恢复 `running` 时，若同时存在未挂载的未投递 `queue.system` 项与既有待发非斜杠用户项，立即调用 `resync_client`（§1 触发条件 4）将新更新重折进最高优先级排队项，否则按 `running` 规则在后续轮次投递；若用户直接调用 `thread.send` 覆写（`rt:abort(false)` 保留队列转 `idle` 再 `start_prompt`），按 §1 剥离既有排队项的过期 `folded_system_ids` 并清空 Pi 旧队列，待 `start_prompt` 挂载 `in_flight_system_ids` 并进入 `running` 后经 `resync_client` 排除 `in_flight_system_ids` 重放队列，避免重复投递 |
| `failed` | 不自动重试；用户发送恢复 `prompt`（`thread.send` 在 `failed` 下直接走 `start_prompt`）时折叠投递 |

#### 3. 投递门控与消费确认

- **统一出站折叠门控**：所有非斜杠出站用户轮次（用户 `prompt` / `steer` / `follow_up`、评论投递、计划 Nudge）均经同一折叠入口挂载待投递 `queue.system` 项，保证 Agent 在下一步必然收到。
- **消费确认点**：仅在 Pi 发出匹配 `wire_text` 的 `message_end`（`role = "user"`）时将对应条目（匹配 `Runtime:start_prompt` 的 `in_flight_prompt_text` 时取 `in_flight_system_ids` 并将其清空；匹配 `pop_matching` 弹出的排队用户项时取该项 `item.folded_system_ids`）置 `delivered = true`、`delivered_at = os.time()` 并同步写盘 `threads.json`；RPC 失败、`abort`、扩展拦截返回 `disposition = "handled"`、`client.on_exit` 或消费前撤回均维持 `delivered = false`（`abort`、RPC 失败、`disposition = "handled"` 与 `client.on_exit` 同时清空 `in_flight_system_ids`）。
- **模块落位（遵循「新增子模块边界」）**：信封构造/转义、出站折叠、消费确认与崩溃对账逻辑集中在新建的 `lua/pide/thread/system_delivery.lua`（不依赖 `queue.lua`，避免域内环）；`lua/pide/thread/queue.lua` 负责 lane 读写、去重（见 §4）、用户队列隔离与 `resync_client` 重放；`lua/pide/thread/runtime.lua` 仅保留薄生命周期钩子（维护 `in_flight_system_ids` 并在 `start_prompt`、`message_end`、`abort`、`client.on_exit`、`reconcile` 转发调用），不吸收阶段二投递与对账逻辑。

#### 4. 崩溃窗口去重策略

- **崩溃窗口**：Pi 在 `message_end`（`role = "user"`）同步将含折叠信封的 `user` 消息落盘至 `session.jsonl`，pide 尚未将 `delivered = true` 写入 `threads.json` 即崩溃。
- **恢复对账**：`thread.restore_workspace` 及重连 `reconcile` 加载 Pi 会话历史（`get_entries` 或离线读取 `session_file`）后，按 §1 定义的锚定头部模式扫描所有 `role = "user"` 消息起始处并解码 JSON 数组，得到已提交 `dedupe_key` 集合；对 `th.queue.system` 中 `delivered == false` 且命中该集合的条目，补标 `delivered = true`，并将 `delivered_at` 解析为整数 Unix 秒（优先解析 Pi 的 ISO-8601 字符串 `entry.timestamp`，解析失败时回退至 `entry.message.timestamp` 换算为整数秒，如毫秒时间戳 `math.floor(ts / 1000)`，仍不可用则回退 `os.time()`），以匹配 `PideSystemQueueItem.delivered_at`（`integer|nil`）schema；随后同步落盘 `threads.json`，再允许新 prompt 发出。
- **边界闭环**：崩溃早于 Pi 写 `session.jsonl` 时，重启后下次 prompt 正常补投（不丢）；崩溃晚于 Pi 写 `session.jsonl` 时，对账命中并补标 `delivered = true`，不再重复投递（不重）。
- **入队幂等（system lane 单独去重）**：`th.queue.system` 保留已投递项的 `dedupe_key`；`thread/queue.lua` 新增专用的 `find_system_by_dedupe_key(th, key)` 扫描 `th.queue.system` 全部保留项（含未投递与已投递）并返回 `item|nil` 供 `enqueue_system` 判重，命中时直接返回既有项、不新增。返回布尔值的 `has_dedupe_key`（`:30`）保持仅扫描 user lane（`steering` / `follow_up`）供 `thread.send` 使用，不与 system lane 交叉冲突；`remove_item`（`:67`）继续拒绝 system lane，`drain_user_queues`（`:104`）保持不排空 system。

#### 5. `run_result` 与 `background_result` 共用协议结论

**完全共用同一协议**：`run_result`、`background_result`（以及 `plan_conflict`、`notice`）复用上述 `thread.enqueue_system`、`PideSystemQueueItem` schema、折叠信封、状态行为、`message_end` 确认点与崩溃对账，无协议分叉。两类事件的必填 `payload.dedupe_key` 均由 thread 域事件订阅者在构造 `payload` 并调用 `enqueue_system(thread_id, payload)` 前填充：优先使用非空 `ev.dedupe_key`（见「跨域接口契约」§2、§6），为空或 `nil` 时按下述各事件规则回退。仅载荷字段取值不同：

- `run_result`：`kind = "run_result"`、`source = { domain = "subagents", run_id = <run_id>, thread_id = <child_thread_id?> }`、`partial = <boolean|nil>`、`evidence = <证据路径列表>`、`dedupe_key` 回退为 `"run_result:" .. run_id`。
- `background_result`：`kind = "background_result"`、`source = { domain = "background", task_id = <task_id> }`、`partial = nil`、`evidence = { log_path }`、`dedupe_key` 回退为 `"background_result:" .. task_id`。
