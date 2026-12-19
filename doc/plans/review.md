# pide.nvim 综合评审意见汇总

> **汇总范围**：综合 `./doc/plans/review-*.md` 全部三份独立评审报告，按 **需求设计**、**交互设计**、**已实现阶段架构与实现评审**、**阶段三实施计划** 四个维度去重整合、交叉校验源码，形成统一的问题清单、优先级与整改路线图。  
> **评审基线**：分支 `ljie-PI/phase3-plan`（`HEAD = 99acfe3`，阶段二实现基线 `22227d8`）。

---

## 来源编号索引与共识概览

### 来源文件编号

| 编号 | 来源文件 | 评审侧重与主要验证手段 | 原始评价概览 |
| :---: | --- | --- | --- |
| **`[R1]`** | `doc/plans/review-astra.md` | 针对性动态实测（独立双进程重启、同名仓库反序、多工具轮、队列拒绝注入、历史 commit 审查、chmod 权限改动、本机 Pi 1.10.0 无模型扩展、Chrome 交互） | 需求 8 / 交互 7 / 功能实现 6 / 架构 8 / 阶段三 7（满分 10） |
| **`[R2]`** | `doc/plans/review-minimax.md` | 静态架构审计、门禁边界分析、`config` / `store` / `schema` 注入链路与测试断言逐行核查 | 四维整体“良好 / 方向正确”，标出 2 处地基缺陷 + 4 处阶段三必补缺口 |
| **`[R3]`** | `doc/plans/review-neon.md` | 全量代码体量与模块职责度量、键盘闭环走查、以及与本机 Pi 1.10.0 官方 RPC 文档（`rpc.md` / `rpc-commands.md` / `json.md` / `rpc-extension-ui.md`）逐字段对照 | 需求 B+(8.2) / 交互 B(7.6) / 实现与架构 B(7.8) / 阶段三 B+(8.0) |

### 优先级定义

- **P0（阻断级）**：普通使用路径下会导致数据丢失/跨仓串写、主线程严重阻塞、真实 Pi 协议不兼容或用户无法上手/无法返回；**必须先于或同步于阶段三新功能解决**。
- **P1（高危级）**：导致执行/审查/交付结果失真、存在已确认逻辑 Bug、核心交互断点，或导致阶段三开发返工的契约/配置/schema 缺口；**对应功能开放前必须解决**。
- **P2（改进级）**：代码膨胀、架构债、测试耗时、CI 缺口、文档口径与较窄边缘场景；**按迭代节奏分批收敛**。

### 三方核心共识速览（多来源共同命中）

| 共识问题 | 来源 | 优先级 | 归属章节 |
| --- | --- | :---: | --- |
| `tabline.render()` 每次重绘同步执行 4–6 次 `git` 子进程，与阶段三不变量 #3 直接冲突 | `[R1][R2][R3]` | **P0** | `ARCH-03`、`P3-01` |
| P3-2 Extension UI 字段契约与真实 Pi RPC 不一致，且缺失超时/并发/异步处理 | `[R1][R2][R3]` | **P0** | `ARCH-04`、`P3-02` |
| Day-0 启动缺失 Workspace 打开/创建入口，未绑定时 `<leader>aa` 静默无反馈 | `[R1][R2][R3]` | **P0** | `REQ-01`、`UX-01` |
| `doc/ui.html` 原型严重失真（缺 `r`/`p` 处理器、残留旧键 `ar`、核心闭环不可触发、键位/Tabpage 冲突） | `[R1][R2][R3]` | **P0** | `UX-02`、`UX-03` |
| PR Review Comments 导入缺少 GraphQL 选型、schema 字段及 `comments/` 序列化支持 | `[R1][R2][R3]` | **P0** | `P3-04` |
| Plan 更新多入口状态转换分裂（`apply_plan_patch` 漏调生命周期钩子、步骤基线/修订失真） | `[R1][R3]` | **P1** | `ARCH-07` |
| Subagent 创建浮窗暴露底层必拒的 `fork`/`compact` 且 UI 嵌套派发绕过深度限制 | `[R1][R3]` | **P1** | `UX-03`、`ARCH-12` |
| `thread/init.lua`（1,932 行）等巨型模块过载，且阶段三仍在向其追加 API | `[R1][R2][R3]` | **P2** | `ARCH-15`、`P3-06` |
| CI 仅跑 `make test` 不跑 `make check` | `[R2][R3]` | **P2** | `ARCH-17` |

---

## 一、需求设计评审（`doc/prd.md`）

**三方一致认可并建议保留的部分**：以代码为中心、保护未保存 buffer 与原生 Vim 操作符（§1.2、§12）；代码/Diff/Plan 统一 `[C-<id>]` 多轮不可变评论模型与人工 `Resolved` 闭环（§6）；清晰区分 Project / Workspace / Thread / Branch / Background 对象，以及“Workspace 隔离代码 vs Thread Merge 仅整理上下文”（§2、§8.4、§9.2）；对 Pi 原生边界保持诚实（§8.1）；阶段三主动裁剪 ACP 多后端、Spec Graph、内置 Skills 与 Scratch Workspace，聚焦 Pi 闭环（`[R1][R2][R3]`）。

---

### `REQ-01`　缺失 Day-0 启动流程与多 Workspace 全局视图需求
- **优先级**：**P0**
- **来源引用**：`[R1][R2][R3]`
- **问题描述**：
  - PRD §4.3 要求支持创建、重命名、切换、挂载、归档、恢复 Workspace，并展示每个 Workspace 的 `branch`、`base`、`ahead/behind`、未提交变更、PR、CI 和活跃任务状态；但 §12.6 又硬性规定“不提供 Workspace 选择器，工作区切换由 tabline 页签完成”。
  - PRD 未定义用户在仓库根目录首次打开 `nvim` 时如何开启第一个 Default Workspace（自动打开还是显式命令），也未定义当工作区进入 Settled 或 Archived 隐藏 Tabpage 后如何发现并切回。
  - 同时 §12.1 说 tabline 是 buffer 页签、只有 Workspace 使用原生 Tabpage，§12.6 又说工作区切换由 tabline 完成，未描述实际采用的两层 tabline（buffer 页签 + `[n/m]` tabpage 指示）机制（`[R2]`）。
- **问题原因**：早期设计强约束“不增全局 leader 入口、不增独立工作区面板”，但未在“首次空态引导”和“多工作区/Settled/Archived 状态总览”两个真实高频场景下做端到端走查。
- **详细修改建议**：
  1. 在 PRD §4.3 明确 **Day-0 启动语义**：保留“用户显式选择 Default Workspace”原则（`[R1]`），定义显式 Ex 命令（`:PideWorkspaceOpen`、`:PideWorkspaceNew`）以及未绑定目录触发任何 `<leader>a…` 时的引导交互（展示 Default / Managed / External 三种选择与写入位置说明）。
  2. 放开 §12.6 对“Workspace 总览”的过度禁令：不占 `<leader>a` 键位的前提下，规定通过 Ex 命令（如 `:PideWorkspaces`）或左导航第二页提供多 Workspace 状态总览，统一展示 Active / Settled / Archived 工作区的 branch、PR、CI、活跃任务并提供一键切换/Park/恢复。
  3. 在 §12.1 与 §12.6 补写“两层 tabline”机制说明，消除与 §4.3 的表述矛盾。

---

### `REQ-02`　多轮工具调用、自动压缩/重试与底层事件的状态映射未定义
- **优先级**：**P1**
- **来源引用**：`[R1][R3]`
- **问题描述**：
  - PRD §6.2–§6.6 将评论回复简化为“Agent Turn 完成后拆解 `[C-<id>]` 进入待确认”，但真实一次评论批次往往跨越多次模型 Turn 和工具调用（例如 Turn 1 调用 `read` 并输出中间进度，Turn 2 才输出最终 `[C-<id>]` 答复）；PRD 未区分“工具轮结束”“最终答复到达”与“用户确认”三个独立节点（`[R1]`）。
  - PRD §5.2 提到“自动 compact 状态”，但全篇未定义自动压缩、上下文溢出恢复、API 限流重试（`auto_retry`）期间 Thread 的状态展示、用户输入队列行为以及异常中断后的恢复语义（`[R3]`）。
  - PRD §1.4 / §5.3 将“窗口隐藏”“进程退出”“宿主崩溃”“只读重开”混写，未明确区分“恢复历史索引”“重接活进程”与“重新派发任务”三件事，以及阶段二“完整 Workspace 生命周期”与阶段三 Settled 的边界（`[R1]`）。
- **问题原因**：需求文档按理想化单轮交互撰写，未向下对齐 Pi 真实的会话事件流（`turn_end` vs `agent_end` vs `agent_settled`、`compaction_*`、`auto_retry_*`）以及多进程重启边界。
- **详细修改建议**：
  1. 在 §5.2 & §6.6 补写状态迁移表：明确多工具轮任务**仅在会话真正沉淀（`agent_settled`）拿到最终答复后**才回写 `[C-<id>]` 并进入 `待确认`，中间工具进度不得提前截断或覆盖。
  2. 补写自动压缩与自动重试期间的 UI 状态（如 `compacting` / `retrying` 展示标签，保持 running 态语义、允许 Follow-up/Steer 排队、失败明确转 `failed`）。
  3. 明确撤回、拒绝、超时、局部缺失 `[C-<id>]` 标签、错误和中断时的用户可见结果与回滚规则。
  4. 明确重启恢复策略：重开默认只读/离线恢复全部历史索引（Threads/Comments/Reviews），不自动重放未确认操作，按需懒启动 Pi 进程。

---

### `REQ-03`　并行隔离降级、Plan 归属与高复杂度机制的边界/性价比问题
- **优先级**：**P1**
- **来源引用**：`[R1][R3]`
- **问题描述**：
  - **独立 Worktree 与未提交 WIP 冲突**（`[R1]`）：§8.2 / §14.4 要求并行任务默认使用独立 worktree，但未提交修改无法自动带入基于 HEAD 的新 worktree，当前静默降级到共享当前工作树，未在 PRD 规定交互确认策略。
  - **Plan 单一 `in_progress` 与并行 `delegated` 的所有权模糊**（`[R1]`）：§11.1 同时规定“同一时刻只有一个 `in_progress`”与“并行处理所有无阻塞步骤”，但未界定主 Thread 本地执行项 vs 多个子代理委派项的边界，以及独立 worktree 产出何时算“委派完成 / 代码已整合 / 结果已验证”。
  - **两项高复杂度需求的 ROI 失衡**（`[R3]`）：§11.3 分步自动提交（默认 `auto_commit = true`）在真实 Agent 频繁使用 `bash` 改文件的场景下因无法归属而极易 fail-closed 拒交，代码投入（1,055 行）与实用命中率倒挂；§8.4 多谱系混合 Common-prefix 物理 Fork Merge 投入达 7,305 行（全仓第 4 大域），心智负担高于大多数并行探索场景的实际收益。
- **问题原因**：早期追求理论完备性，对“自动执行”与“人工确认”之间的权衡以及真实 Agent 工具行为特征估计偏乐观。
- **详细修改建议**：
  1. 区分**只读审查**与**可写任务**的降级策略：可写任务因 WIP/脏树无法隔离时，创建前显式展示实际执行目录、共享写入者与冲突文件，让用户选择“显式确认共享”或“先暂存/提交 WIP”，而非静默降级。
  2. 在 §11.1 明确：主 Thread 最多 1 个本地 `in_progress`，多个 `delegated` 分别绑定 `run_id`、`worktree` 与修订；将“子代理完成”“变更已合入主工作区”“验证通过”拆为独立状态，不自动等同。
  3. 评估将 §11.3 `plans.auto_commit` 默认值调整为 `false`（或重新定位为“生成建议 commit message + 文件清单 + 人工确认提交”）；对 §8.4 Merge 保持既有能力稳定，不再叠加更复杂谱系特性。

---

### `REQ-04`　验收标准（§14）覆盖不均且缺失非功能需求
- **优先级**：**P1**
- **来源引用**：`[R1][R2][R3]`
- **问题描述**：
  - **非功能需求完全缺失**（`[R2][R3]`）：缺少性能预算（长 transcript、大 diff、tabline 渲染耗时、多 workspace 内存占用）、资源硬上限具体默认值与验收方式（§8.3 只写“由宿主统一硬性限制”未给数值）、`.pide/` 持久化数据保留/清理策略、以及 Agent 权限与安全模型。
  - **功能验收覆盖严重失衡**（`[R1][R2]`）：§14 对 Comments 和 Merge 写得很细，但 §5.3（历史恢复、compact、搜索、删除）、§8.3（子代理预算与自治边界）、§9（后台命令精确停止与宿主退出清理）、§11.3（分步提交）、真实审查质量、PR 写入、CI、Settled 及 Extension UI 失败恢复几乎空白。
- **问题原因**：§14 延续了阶段一以 Comments/Merge 为核心的验收框架，阶段二和阶段三新增大量能力后未按端到端工作流同步补齐失败与非功能验收项。
- **详细修改建议**：
  1. 新增「非功能需求与资源护栏」章节，明确量化基线：如 tabline 渲染 0 同步外部进程、大 diff 文件数/体积降级阈值、子代理默认 `max_depth = 2 / max_concurrency = 4 / max_spawns_per_thread = 16`、后台日志上限 `1MB`、`.pide/` 清理规则与 Agent 高危写操作授权矩阵。
  2. 将 §14 重构为**按工作流组织的验收表**（覆盖首次启动→评论、重启恢复、后台命令、子代理预算/高危弹窗、历史 commit 审查、PR 写操作与过期授权、Settled 生命周期），每条写明：用户入口、前置状态、预期 UI、持久化结果、失败后恢复路径（`[R1]`）。
  3. 明确区分模拟单测验收与真实 Pi CLI / 真实 GitHub 联调验收。

---

### `REQ-05`　PRD 与代码/上游协议存在多处口径漂移
- **优先级**：**P1**
- **来源引用**：`[R2][R3]`
- **问题描述**：
  - **Remote Project 无归属**（`[R2][R3]`）：§3 / §4.1 承诺 SSH / Tailscale 远程体验与本地一致，但三个交付阶段表和 §14 均未纳入，`lua/` 中无任何 ssh/tailscale 适配；且单写者锁按 `hostname` 判定，容器/远端环境变化易误降级只读。
  - **Steer 消费模式冲突**（`[R3]`）：§5.2 写“默认合并消费已排队的全部 Steer”，但 Pi RPC `set_steering_mode` 默认为 `"one-at-a-time"`，PRD 未声明 pide 是否强制下发 `set_steering_mode("all")`。
  - **Subagent 角色与上下文模式落差**（`[R3]`）：§8.2 列出 `scout、planner、worker、reviewer` 角色及继承/压缩上下文，实际阶段二仅落地 `worker`/`reviewer` 与 `fresh` 模式，阶段三也未明确是否补齐。
  - **键位“当前”口径超前**（`[R2]`）：§12.6 将阶段三目标态 13 项键位表述为“当前”，而基线代码（`keys.lua`）、`README.md`、`doc/pide.txt` 仍是 11 项旧键位。
- **问题原因**：阶段三规划阶段直接把目标态改写进 PRD，但未同步给各项需求标注交付阶段归属或裁剪未实现承诺。
- **详细修改建议**：
  1. 明确 Remote Project 的真实前提（仅支持 SSH 登录远端运行远端 Neovim，非本地挂载远端仓库），或直接移入“非目标 / 未来规划”。
  2. 明确 pide 在启动 Pi 会话时是否显式调用 `set_steering_mode("all")` 以对齐 §5.2，或者将 §5.2 改为遵循 Pi 当前配置。
  3. 对 §8.2 的角色（`scout`/`planner`）和上下文模式（`fork`/`compact`）做出明确裁决：要么写入阶段三补齐计划，要么在 PRD 标注当前仅支持 `worker`/`reviewer` + `fresh`。
  4. 将 §12.6 的“当前 `<leader>a` 键位共 13 项”标注为“阶段三目标（P3-1a 生效）”，与现状文档保持一致。

---

### `REQ-06`　PR 章节混杂“软工作流约定”与“插件硬软件需求”
- **优先级**：**P2**
- **来源引用**：`[R3]`
- **问题描述**：PRD §10.1 / §10.2 将“清理临时文件”“验证最终 tree，不机械重复已经有效的检查”“UI 变化提供截图或录屏”等人工/Prompt 引导型约定，与 `preflight` 阻断、`gh` 创建、授权门禁等硬软件功能混写在一起。
- **问题原因**：直接将人工 PR Checklist 语义搬入 PRD，未切分“插件可静态/程序化强制检查项”与“交给 LLM/模板提示项”。
- **详细修改建议**：将 §10 明确拆分为「插件强制 Preflight 与授权门禁」（可测、可阻断）和「PR 模板与 Agent 撰稿引导」（软提示，纳入 `pr/body.lua` Prompt），避免误导验收标准。

---

## 二、交互设计评审（`doc/ui.html` 及核心交互流）

**三方一致认可并建议保留的部分**：右侧 Dock 仅展示评论摘要、`j/k` 移动不自动跳转、`Enter` 显式定位并保护 `[+]` 未保存窗口；双 Buffer Thread 放宽敞主区；代码/Diff/Plan 仅占 `<leader>a` 前缀且零原生 Vim 键污染；不使用 `virt_lines` 侵入源码正文；底部 Shelf 承载 Queue ⇄ Background 双页；三步 Merge 明确目标与摘要预览；专用窗口统一 `winfixbuf = true`（`[R1][R2][R3]`）。

---

### `UX-01`　初次进入静默无反馈 + 进入 Thread 后存在纯键盘返回死胡同
- **优先级**：**P0**
- **来源引用**：`[R1][R3]`
- **问题描述**：
  - **首次启动无反馈**（`[R1][R3]`）：仅执行 `require("pide").setup()` 后按 `<leader>aa`，`ui/tabline.lua:437–442` 返回 `nil, "no active workspace"`，而 `lua/pide/keys.lua:20–26` 直接丢弃返回值，用户屏幕上无任何提示或窗口变化。
  - **Thread Buffer 纯键盘陷阱**（`[R1][R3]`）：PRD 与原型约定 Thread 不绑 `q`、“切页签即返回”；但实际 `ui/views.lua:430–439` 对 transcript 和 composer 均启用了 `winfixbuf = true`，导致 `<C-^>`、`:b#`、`:bn`、`:e` 全部报 `E1513`；`<Tab>` 在 Thread 内是切另一个 Thread；再按 `<leader>aa`（`ui/tabline.lua:433–485`）只会重新激活同一 Thread 页签；且 `:PideTabNext` / `:PideTabPrev` 无默认快捷键。不配自定义键、不用鼠标的用户按 `<Space>aa` 后**只能手敲 Ex 命令返回代码**。
- **问题原因**：`keys.lua` 未统一处理动作错误回报；`winfixbuf = true` 保护面板的同时堵死了 Vim 原生切 buffer 路径，又未在 Thread buffer 或 `<leader>aa` 上提供对称的纯键盘返回路径。
- **详细修改建议**：
  1. 在 `keys.lua` 中统一检查动作返回值与 `workspace.current()`：无活跃 Workspace 时弹出引导选择器（打开当前仓库为 Default / 创建 Managed / 挂载 External），绝不静默吞错。
  2. 为 `<leader>aa` 增加 **toggle 返回语义**：当当前焦点已在 Thread transcript 或 composer 窗口时，再按 `<leader>aa` 自动切回上一个文件/Diff 页签（保留光标、选区与未保存修改）。
  3. 在 Thread transcript buffer 中补充纯键盘页签返回/切换键（例如 `<BS>` 返回上一个非 Thread 页签，或 `g[`/`g]` 切换同工作区 peer tab），并在 winbar/文档清晰标出。

---

### `UX-02`　`doc/ui.html` 原型严重失真且三大核心闭环不可走通
- **优先级**：**P0**
- **来源引用**：`[R1][R2][R3]`
- **问题描述**：
  - **评论回复与重定位闭环无法触发**（`[R2][R3]`）：`simulateAgentReplyComments`（`ui.html:1831`）与 `simulateAgentWrite`（`:2029`）以及 `setTotalCols`、`toggleDirty`、`cycleThreadState` 全文件只有定义、无任何按钮或调用，导致新发评论永远卡在“处理中/已排队”，PRD §6.6 核心闭环无法演示。
  - **13 项键位只实现 11 项且残留旧键文案**（`[R1][R2][R3]`）：引导条（`:2870–2905`）列出 `r`=AI 审查、`p`=Plan doc，但 `keydown` 的 `space_a` 分支（`:3110–3159`）未处理 `r` 和 `p`（静默忽略）；同时 `:1980`、`:2131`、`:2317`、`:2648` 多处提示仍写旧键 `Space a r`。
  - **Shelf 键盘完全不可达**（`[R2]`）：`<Space>aq` 调用无参 `toggleShelf()`（`:3117`），而 `toggleShelf(tab)`（`:1984`）仅在带 `tab` 参数时设置 `focusedPane = "shelf"`；Shelf 全部按键（`Tab/1/2`、`j/k`、`r`、`X`）均要求 `focusedPane === "shelf"`，键盘打开 Shelf 后无法撤回队列或停后台任务。
  - **前缀键作用域越界**（`[R1]`）：`ui.html:3133–3139` 仅在代码/Diff 启动 `<Space>` 前缀，在 Thread 按 `Space a q` 会直接误触 Thread 局部 `a` 切换评论栏。
- **问题原因**：`ui.html` 在多轮需求改版（删调试抽屉、改 13 项键位）时只改了静态 HTML 文本/文案，未同步更新 JS 状态机与键盘分发器，且缺乏原型交互自检。
- **详细修改建议**：
  1. 若继续把 `doc/ui.html` 作为可执行规格，必须先完成三项止血修复：
     - 将引导浮窗与 `keydown` 分发绑定到**同一份键位配置表**（单一事实来源），补齐 `r`/`p` 分支或明确标“待模拟”，清理全部旧 `Space a r` 文案；
     - 修复 `toggleShelf()` 无参打开时自动聚焦 `shelf`（关闭时归还原焦点）；
     - 恢复轻量演示触发器（模拟 Agent `[C-id]` 回复、外部改写/行移/outdated、脏 `[+]` 保护、80/100/140 列宽切换）。
  2. 更务实的长期策略：明确 `doc/ui.html` 的定位——要么裁剪为“阶段一基础布局历史参考”并在顶部标明以 `doc/prd.md` + `doc/pide.txt` 为准，要么聚焦补齐三个高风险流程原型（空项目→首批评论、后台确认弹窗→恢复原编辑位、修订→复审→PR 确认）（`[R1]`）。

---

### `UX-03`　原型与实现/PRD 存在架构、局部键与可执行选项冲突
- **优先级**：**P1**
- **来源引用**：`[R1][R2][R3]`
- **问题描述**：
  - **Workspace / Tabpage 模型互相矛盾**（`[R1][R3]`）：PRD §12.1 与实现均以原生 Tabpage 隔离 Workspace；但 `ui.html:2121–2145,2224` 仍把工作区、用户独立 Tabpage 与 Thread 混排，并写着“Workspace 与 Tabpage 解耦：默认原地切换工作区，仅显式按 t 时新建 Tabpage”。
  - **Thread 局部键冲突**（`[R1][R3]`）：`ui.html` 规格表（`:446`）与 JS（`:3182–3223`）写 Thread 内按 `a`/`1`/`2` 开关评论栏、`m` 打开 Merge；实际 `lua/pide/ui/thread_actions.lua` 中 `a` 是**附加图片**、`P` 是 Plan、`X` 是停子代理、`.` 是菜单，并无 `1`/`2`/`m`。
  - **Subagent 创建 UI 暴露不可执行选项**（`[R1][R3]`）：`ui/subagent_create.lua:25,1034–1049` 允许用户选择 `context_mode = fresh / fork / compact`，但原生执行端 `subagents/native.lua:625,837–840` 仅支持 `fresh`，选择后提交必然报错。
  - **原型缺失全部阶段二/三核心界面**（`[R2][R3]`）：缺少 Plan buffer/Plan 评论、Reviewer 启动与 finding 闭环、Subagent 创建/fan-out、Extension UI 4 类弹窗 + Widget/Status、PR Preview & Status、Workspace Settled，以及 Queue 删除/清空/改道与 Thread 搜索/重命名。
- **问题原因**：阶段二功能快速落地并调整了大量实际键位，但原型文档未随代码同步更新；UI 表单编写时硬编码了枚举列表，未查询底层 `capabilities()`。
- **详细修改建议**：
  1. 对齐 `ui.html` 的两层导航表述与 Thread 局部键表至真实代码实现（`thread_actions.lua` 与 `README.md`）。
  2. `ui/subagent_create.lua` 的 `context_mode` picker 改为动态读取 `subagents.capabilities().optional.context_modes`（`[R1][R3]`），隐藏或禁用不可用项并提示“需分叉历史请使用 Thread Fork（`f`）”。
  3. 同步更新 PRD / README / `doc/pide.txt` / `ui.html` 键位与能力矩阵，保证四处口径一致。

---

### `UX-04`　`<leader>a` 键位重排高频倒挂、跨面板同键语义分裂与双层 Tab 负担
- **优先级**：**P1**
- **来源引用**：`[R1][R3]`
- **问题描述**：
  - **高频/低频按键倒挂 + 迁移误触发风险**（`[R1][R3]`）：阶段三把高频侧栏开关 Comment Dock（`r` → `R`）与 Left Nav（`l` → `L`）改为需按 Shift 的大写键，却把低频重操作 `:PideReviewRun`（会启动 LLM 子代理）放到原评论栏的无 Shift 键 `<leader>ar` 上。既加重高频操作负担，老用户肌肉记忆按 `<leader>ar` 想看评论栏时还会误弹/误触发 AI 审查。
  - **跨面板 `r`/`R` 语义严重分裂**（`[R3]`）：同一字母在 6 个界面对应 6 种动作（全局 `r`=AI 审查/`R`=评论栏；Thread `r`=撤回队首；Dock `r`=Resolved/`R`=Reopen；Nav `R`=Rename；Review `R`=AI 审查；PR Panel `r`=Refresh/`R`=Mark Ready）。
  - **双层 Tab 认知冲突**（`[R3]`）：用户看着顶部 tabline 里的 `jwt.lua | pide://thread/t1`，习惯性按 `gt`/`gT`，实际切走了整个 Workspace Tabpage 而非文件页签。
- **问题原因**：受限于 13 项 `<leader>a` 前缀硬边界以及各独立面板分别就地起名，缺乏全局键位人体工学与记忆一致性审计。
- **详细修改建议**：
  1. 重新评估 `<leader>a` 迁移方案：优先保留高频键 `<leader>ar`（Comment Dock）与 `<leader>al`（Left Nav），用 `<leader>ad`（Diff）与 `<leader>aR`（AI 独立审查）；若坚持 `L`/`R` 左右对称，则 `:PideReviewRun` 务必**永远先开预览确认浮窗**（展示 scope、模型、成本预估，绝不一键直跑 LLM）（`[R1]`），并在早期版本于引导栏标注迁移提示。
  2. 在面板设计上尽量收敛通用动作键（如 `R` 尽量统一用于 Refresh 或破坏性次级操作，Rename 改用 `r`/`e` 以外不易混淆的键或菜单，并在每个面板底部/winbar 展示简短键提示）。
  3. 在 tabline 右侧增强 Workspace Tabpage 与 Buffer 页签的视觉分层（例如突出 `[WS 1/2: feat/auth]`），降低 `gt` 误操作率。

---

### `UX-05`　窄屏自适应、浮窗定位、焦点归还与原型状态机边界漏洞
- **优先级**：**P1**
- **来源引用**：`[R1][R2]`
- **问题描述**：
  - **窄屏尺寸未接入实际列宽**（`[R1][R2]`）：浏览器缩至 760px 时 `ui.html` 的 `state.totalCols` 仍固定 140，Dock 固定 356px、nav 215px、Shelf 176px、composer 112px，在 80×24 终端下不可用；仅 Diff 有 `<78` 列降级，缺少 Dock / nav / Shelf 折叠优先级，且评论浮窗只按 `min(20 + line*20, 420)` 定位，无滚动、底部翻转与 resize 处理（注：Lua 实现 `review/session.lua:191–215` 已有宽度计算，此处主要为原型与窄屏通用规范缺口）。
  - **原型焦点与状态机多处缺陷**（`[R2]`）：`toggleLeftNav` 关闭时硬把焦点还给 `code`（在 Thread 视图错误）；`jumpToCommentLocation` 在 Thread tab 中切 `centerMode` 不换 tab 且浮窗缺 `returnPane`；Thread 内 `Tab` 切 Thread 不更新 tabline 标签；待发追问态按 `r` 静默丢弃 `draftFollowUp`；`queued`/`processing` 态浮窗仍提示 `r Resolved` 但按键无反馈；`dismiss` 后无 `restore` 入口；`sendTargetById` 找不到目标静默回退当前 Thread；多行评论只在首行画锚点；评论 ID 按长度生成跨区冲突。
- **问题原因**：原型脚本缺少严格的焦点栈与状态不变量校验；窄屏布局规范只覆盖了 Diff 视图，未覆盖全面板组合。
- **详细修改建议**：
  1. 在 PRD / UI 规范中补齐**全工作台窄屏策略**：定义 80×24 / 100×30 下 Dock、Left Nav、Shelf 的互斥折叠优先级与最小可用宽度，并规范浮窗边界翻转与 `VimResized` 重排逻辑。
  2. 若维护 `ui.html`，逐项修复焦点归还栈（记录进入前窗格）、`draftFollowUp` 丢弃确认提示、`queued`/`processing` 态隐藏 `r Resolved` 提示、以及按等宽字符宽自动计算 `totalCols`。

---

### `UX-06`　底部 Shelf 高度局促、单条评论发送链路偏长与点击依赖
- **优先级**：**P2**
- **来源引用**：`[R2][R3]`
- **问题描述**：
  - `ui/shelf.lua:16` 固定 `SHELF_HEIGHT = 6`，扣掉标题与分隔线只剩 4 行数据区，Queue + Background 稍多即频繁滚动（`[R3]`）。
  - 代码中 `<Space>ac` 写完一条评论草稿后若只想立即发给当前 Thread，仍须切 Dock → 确认勾选 → 按 `s`，链路偏长（`[R3]`）。
  - 原型中 Thread / composer `⋯` 菜单及列表项过度依赖 `onclick`，真实 TUI 需保证全部功能有清晰键盘路径（`[R2]`）。
- **问题原因**：面板高度硬编码为小常量；为严防单条评论“直发按钮”打破批量投递模型，未在用户引导中清晰区隔 `<Space>as` 与 `<Space>ac`。
- **详细修改建议**：
  1. 将 Shelf 高度改为可配置或按 `vim.o.lines` 动态夹紧（如默认 `math.min(10, math.max(6, math.floor(vim.o.lines * 0.25)))`）。
  2. 在文档和 `<leader>a` 引导中明确区隔：`<Space>as`/`S` = 单次即时提问（不落 `[C-id]`），`<Space>ac` = 可追踪/多轮批量审查评论；确认所有 `⋯` 菜单动作均可通过 `.` 快捷键纯键盘触发。

---

## 三、已实现阶段（Phase 1 & 2）架构与实现评审

**三方一致认可并建议保留的架构资产**：
- `tests/arch_guard.lua` 以手写 Lua Tokenizer 静态守卫 9 个封闭域、无环 `DOMAIN_RANK` 层级、域内无环、内部模块不反引门面及测试白名单，并自带自测断言（`[R1][R2][R3]`）。
- `lua/pide/init.lua` + `lifecycle.lua` 统一注册自底向上启用、精确逆序 `reset_all` 与 L4 回调注入（`[R1][R2][R3]`）。
- 跨平台底层基础设施扎实：原子写 + Windows 重试（`workspace/fs.lua`）、`"wx"` 单写者锁（`workspace/lock.lua`）、POSIX 进程组 + Windows Job Object / `start_token`（`process.lua`）、临时索引无侵入未提交快照（`review/snapshot.lua`）、可注入 `pr/gh.lua` runner、以及 `ui/buffers.lua` 的 500 行懒加载 + `>2k` 局部降级 TS + 40ms 流式节流基准测试（`[R1][R2][R3]`）。

---

### `ARCH-01`　正常重开后未自动恢复 `threads`/`comments`，首次写入覆盖磁盘历史
- **优先级**：**P0**
- **来源引用**：`[R1]`（F1，经本次源码核验 100% 确认）
- **问题描述**：
  - 两个独立 Neovim 进程先后执行 `setup() → workspace.open_default(repo)` 打开同一仓库：进程 1 写入 1 条 Thread 和 1 条 Comment；进程 2 打开后内存中 `threads` 与 `comments` 均为 0 条，只要新建一条 Thread（如 `<leader>aa` 自动创建）或新建一条 Comment（编号重新从 `C-1` 开始），就会直接用当前内存写回 `.pide/threads.json` 与 `.pide/comments.json`，**彻底覆盖进程 1 留下的全部历史索引、草稿和评论**。
- **问题原因**：
  - `workspace/init.lua:154–156` 在打开工作区时发出 `workspace.on_open` 事件。
  - `background/supervisor.lua:148`、`subagents/init.lua:90,251`、`review/init.lua:183` 均订阅了 `workspace.on_open` 自动恢复，唯独 **`thread/init.lua:1905–1911` 和 `comments/init.lua:97–103` 完全未订阅 `workspace.on_open`**。
  - 现有测试（`tests/test_thread.lua:281`、`tests/test_comments.lua:165–166`）手动调用了 `restore_workspace()`，绕过了真实用户入口导致缺陷漏网。
- **详细修改建议**：
  1. 在 `thread.enable()` 与 `comments.enable()` 中订阅 `workspace.on_open`，在工作区打开时按明确顺序（`workspace → background → subagents → thread → comments → review`）自动执行离线索引恢复（仅加载持久化索引，不自动启动 Pi 进程）。
  2. 为每个域记录 `restored_by_ws[ws_id]` 标记：**未完成恢复或恢复读取失败（如磁盘 JSON 损坏）时，严禁触发覆盖写回**，改为报错/降级只读，同时传播 `thread/store.lua:172–192` 当前忽略的写错误。
  3. 增加独立双进程 Neovim 端到端回归测试，直接走 `setup → open_default → 创建 → 重开 → 追加`，断言旧 Thread、旧评论与 `C-<id>` 序列号全部保留。

---

### `ARCH-02`　Workspace ID 跨进程不稳定，撤回队列可改写其他同名仓库已发送评论
- **优先级**：**P0**
- **来源引用**：`[R1]`（F2）
- **问题描述**：
  - 存在两个不同目录但同名（如都叫 `repo`）的 Git 仓库 A 和 B。A 的 `C-1` 在排队中，B 的 `C-1` 已收到答复。在下一进程中反序打开 B、A 并恢复，撤回 A 的队首项后，**A 的 `C-1` 仍保持 `sent`，B 的已发送 `C-1` 却被错误回滚成 `draft`**。
- **问题原因**：
  - `workspace/init.lua:45–47` 按目录basename + 本次进程内打开序号（如 `ws-default-repo-1`、`ws-default-repo-2`）生成动态 `ws.id`，跨进程完全不稳定。
  - 恢复时 `thread/store.lua:46,71–74` 只更新了 Thread 顶层 `ws_id`，未更新队列项内嵌的 `comment_dispatches[].ws_id`；`comments/protocol.lua:36–41` 优先使用旧进程保存的 `ws_id`，导致 `comments/dispatch.lua:228–236` 将回滚路由到碰巧撞 ID 的另一个工作区。
- **详细修改建议**：
  1. 为 Workspace 生成**基于规范化真实路径（或持久化 UUID 存于 `.pide/artifacts/workspace.json`）的稳定 `ws_id`**，杜绝依赖进程打开顺序生成 ID。
  2. 对历史数据兼容：同区评论批次在回滚时优先以所属 Thread 的当前 `th.ws_id` 重新绑定；显式跨区来源必须校验目标 Workspace 的稳定 `project_id` + 规范化 `root` 路径，身份不匹配时拒绝写入并提示用户，绝不静默改写其他仓库数据。
  3. 增加同名双仓库反序重开 + 撤回回归测试。

---

### `ARCH-03`　`tabline.render()` 每次重绘同步执行 4–6 次 `git` 子进程
- **优先级**：**P0**
- **来源引用**：`[R1][R2][R3]`（三方共同最高优先级共识）
- **问题描述**：
  - `ui/tabline.lua:249` 注册 `vim.o.tabline = "%!v:lua.require'pide.ui'._render_tabline()"`，其 `M.render()`（`:681–684`）在每次 Neovim 重绘 tabline 时直接调用 `workspace.get_status(ws.id)` → `workspace/lifecycle.lua:109–168` `compute_git_status(ws)` → 最多 5 次同步 `util.run_git()`（`vim.system(...):wait()`）。
  - `[R1]` 实测在小型临时仓库连续调用 10 次 `_render_tabline()` 就启动了 **50 个 Git 进程**，单次耗时 22–32ms；在大仓或 Windows 上会直接拖垮交互帧率。同时 `ui/views.lua:161` 渲染 winbar 时也会触发会话扩展探测（`[R1]`）。
  - 这也直接违反 `doc/plans/phase3.md` 的全局不变量 #3（渲染路径严禁同步外部命令）。
- **问题原因**：`workspace/lifecycle.lua` 未对本地 Git 状态建立异步缓存，把昂贵的 `git status --porcelain` / `git rev-list` 直接挂进了高频无防抖的 Neovim 状态栏渲染热路径。
- **详细修改建议**：
  1. 在 `workspace/lifecycle.lua` 建立按 `ws_id` 索引的内存状态快照表，新增零阻塞的 `workspace.get_cached_status(ws_id)` 专供 `tabline.render()` 读取（缓存未命中时展示已知 `ws.branch` 并异步触发一次刷新）。
  2. 新增 `workspace.refresh_status_async(ws_id)`：使用异步 `vim.system(cmd, opts, cb)` + single-flight 去重 + 短防抖，挂载到 `BufWritePost`、`FocusGained`、workspace 切换、Pi `tool_execution_end`、step commit 与 PR 操作完成等事件，刷新后调用 `vim.schedule(redrawtabline)`。
  3. 同步确保 `ui/views.lua:161` 的 `pi_subagents_status` 渲染路径只读内存缓存，不触发外部命令或磁盘重读。
  4. 新增自动化回归测试：连续渲染 `_render_tabline()` 10 次期间拦截外部进程派发，断言外部进程数为 **0**。

---

### `ARCH-04`　真实 Pi RPC 协议偏离与同步阻塞（被 `mock_pi.py` 掩盖）
- **优先级**：**P0**
- **来源引用**：`[R1][R3]`（`[R2]` 亦提及同步阻塞点）
- **问题描述**：
  - **缺失 `agent_settled` / `willRetry` / 自动压缩与重试事件**（`[R3]`）：对照真实 Pi 1.10.0 RPC 文档，`agent_end` 仅表示单轮底层 run 结束（后续仍可能自动重试、溢出压缩或消费排队指令），`agent_settled` 才是会话级空闲终点且携带 `aborted` 字段。当前 `thread/runtime.lua:348–371`、`:606` 与 `subagents/native.lua` 全部在 `agent_end` 即切 `pi_streaming = false` 和 `idle`/`unread`，全仓对 `agent_settled`、`willRetry`、`compaction_*`、`auto_retry_*`、`queue_update` 零处理。
  - **同步 `call_sync` 冻结主线程且 5s 超时过短**（`[R1][R2][R3]`）：
    - `[R1]` 用本机 Pi 1.10.0 实测一个发出确认弹窗的斜杠命令：`runtime.lua:522` 的 `client:call_sync("prompt", 5000, ...)` 在等待用户响应超过 5 秒后直接报 `rpc timeout`，Thread 永久卡在 `failed` 且残留挂起请求；
    - `runtime.lua:586` 的 `client:call_sync("compact", 5000)` 同步等待 LLM 压缩（真实模型常需 10–30s+），必超时且卡死 Neovim 5 秒；
    - `runtime.lua:775–830` 的 `run_ephemeral`（Merge 摘要 / PR body）同步阻塞主线程最多 15 秒；`pr/gh.lua` 默认 `vim.wait` 15 秒。
  - **`tool_execution_end` 路径提取与真实 Pi 不符**（`[R3]`）：`runtime.lua:332` 读 `ev.result.path`，但真实 Pi `result` 为 `{ content = [...], details = {...} }`，路径位于 `tool_execution_start.args.path`，导致每次工具调用（含只读 `read`/`grep`/`ls`）均退化为全工作区 buffer 扫描。
  - **Steer 消费模式与会话名未同步 Pi**（`[R3]`）：未调用 `set_steering_mode` 与 `set_session_name`。
- **问题原因**：全部 21 个测试套件仅跑在自研 `tests/mock_pi.py` 上，未与真实 `pi --mode rpc` 建立协议样本校验，且早期为简化 Lua 控制流过度依赖 `vim.wait` 同步包装。
- **详细修改建议**：
  1. 升级 `thread/runtime.lua` 与 `subagents/native.lua` 事件状态机：
     - 区分 `agent_end`（若 `ev.willRetry == true` 保持运行态）与 `agent_settled`（权威空闲/中止信号，兼容旧 mock 无 `agent_settled` 时平滑降级）；
     - 监听 `compaction_start`/`compaction_end`、`auto_retry_start`/`auto_retry_end`、`queue_update` 并透传 UI 事件。
  2. 将 `prompt`、`compact` 改为**异步回调 RPC**（把“等待用户扩展弹窗时间”与“RPC 通道超时”彻底解耦）；将 `run_ephemeral` 升级为异步回调 + 轻量进度提示/可取消机制，不再 `vim.wait` 冻结编辑器。
  3. 在 `Runtime` 中用 `active_tool_paths[toolCallId]` 记录 `tool_execution_start.args.path`，于 `tool_execution_end` 按工具类型仅对写工具刷新目标文件（仅无路径写工具才退化扫描工作区）。
  4. 采集脱敏真实 Pi 1.10.0 RPC 帧更新 `tests/mock_pi.py` 并建立可选的真实 Pi 契约冒烟脚本。

---

### `ARCH-05`　`clear_queue` 失败时撤回误报成功且导致保留项重复执行
- **优先级**：**P1**
- **来源引用**：`[R1]`（F3）
- **问题描述**：
  - 让 A、B 两条消息在运行中的 Thread 排队，若 Pi 的 `clear_queue` 明确返回拒绝/错误，用户撤回 A 时 UI 仍返回成功并将 A 回填草稿，但实际执行顺序变成了 **A、B、B**（已撤回项仍执行且保留项重复重放）。
- **问题原因**：
  - `thread/init.lua:772–779` 先从本地队列移除 A，再调用 `maybe_resync_running_client`；
  - `thread/queue.lua:406–449` 的 `resync_client` 忽略了 `clear_queue` 的失败结果，直接向 Pi 再次补发本地剩余项 B；
  - `thread/init.lua:667–681` 初次发送 `steer`/`follow_up` 时也未处理 RPC 拒绝回调。
- **详细修改建议**：
  1. 在 `resync_client` 与入队路径严格区分三种远端结果：**已确认成功**、**明确拒绝**、**超时/未知**。
  2. `clear_queue` 明确拒绝时：**中止重放、恢复本地被删项、不回滚评论/草稿、向用户报错**；超时/未知时先通过 `get_state` / `queue_update` 核对远端真实队列后再决策，绝不盲目重放。
  3. 以“实际执行次数、顺序、草稿内容、评论状态、`queue.system` 不重复”五项联合验收队列撤回/删除/改道。

---

### `ARCH-06`　多轮工具调用下评论误存中间进度，立即发送路径状态不同步
- **优先级**：**P1**
- **来源引用**：`[R1]`（F4）
- **问题描述**：
  - 同一个评论批次触发 Agent 先调用 `read` 工具并输出中间说明 `Checking app.lua`，第二轮才输出最终回复 `[C-1] Actual answer`；结果 Thread 中有最终答复，但评论只保存了中间进度 `Checking app.lua`，真正的答复被丢弃。
  - 另一路径中，空闲 Thread 立即执行评论发送时，`comments/dispatch.lua` 仅广播了 `processing` 事件但未写入评论的 `runtime_status`，导致评论在尚未收到回复时就可被标记 `Resolved` 且后续回复被跳过。
- **问题原因**：
  - `thread/runtime.lua:190–215,326–327` 在每次 `turn_end` 都清空 `self.active_turn`，`comments/dispatch.lua:182–185` 收到后续无 `comment_ids` 的轮次时直接忽略。
  - `comments/dispatch.lua:163–175,196–202,357–363` 的状态更新与事件通知走了不同分支。
- **详细修改建议**：
  1. 将批次关联信息（`comment_ids` / `comment_dispatches`）从单次 `turn_end` 提升为**跨工具轮的 prompt 批次生命周期**：仅在收到无后续工具调用的最终回复（或 `agent_settled` / 队列下一条用户消息消费 / 中止错误）时才归档并清空。
  2. 统一立即发送与排队消费的 `processing` 状态写入入口，确保状态字段变更与 UI 通知同源，彻底禁止处理中评论被提前 Resolved。
  3. 补充“多工具轮 + 最终 `[C-id]` 回复”与“立即发送期间禁 Resolve”的回归测试。

---

### `ARCH-07`　Plan 多入口状态转换分裂与 `apply_plan_patch` 漏调生命周期钩子
- **优先级**：**P1**
- **来源引用**：`[R1][R3]`（`[R1]` F9）
- **问题描述**：
  - `thread/init.lua:1306–1342` 的 `M.apply_plan_patch` 提交计划后**完全未调用 `run_plan_lifecycle_hooks`**（而 `set_plan:1302`、`record_plan_step:1362`、`reopen_plan_step:1387` 均有调用）。导致 Agent 通过 `pide-plan-patch` 把步骤推进到 `in_progress` 时不采集 Git baseline（后续写入报 `no active step baseline`），标记 `done` 时既不触发自动提交也不生成 `plan_pr_report`。
  - 同一次 UI 更新同时将步骤 A 标记 `done` 且将步骤 B 标记 `in_progress` 时，`run_plan_lifecycle_hooks`（`thread/init.lua:1183–1214`）先为 B 拍基线、再提交 A，导致 B 的基线包含 A 的未提交改动，后续误报外部变更（`[R1]`）。
  - 通过普通状态编辑（`ui/plan_view.lua:386–389`）重开已批准步骤并再次提交时，未创建新修订，仍覆盖/挤在 revision 1 且保留旧 `approved` 状态（`[R1]`）。
- **问题原因**：`set_plan`、`apply_plan_patch`、`record_plan_step`、`reopen_plan_step` 四条入口各自拼装钩子逻辑，缺少统一的状态转移差异处理器。
- **详细修改建议**：
  1. 抽离统一的 `thread/plan_lifecycle.lua`（顺便给 `thread/init.lua` 瘦身），所有 Plan 变更入口统一走同一个前后差异转换函数：
     - 严格按 **“先完成旧步骤提交 → 再为新 `in_progress` 步骤采基线 → 最后评估完成态 PR 报告”** 的顺序执行；
     - 任何入口将已 `done` 步骤改回非 `done` 时，统一触发新 revision 追加并使旧 `review`/`approved` 与旧 `plan_pr_report` 失效。
  2. 明确“记录状态事实”与“授权执行自动提交”的边界：若 Agent 是在干完活后才补发 `in_progress`/`done` patch，不得事后追认未观察到的写入归属。

---

### `ARCH-08`　Step Auto-Commit 归属未校验文件模式，外部改权限被静默提交
- **优先级**：**P1**
- **来源引用**：`[R1]`（F8）
- **问题描述**：
  - Linux 下 mock Pi 编辑 `app.lua` 后，外部对其执行 `chmod +x`（`100644 → 100755`），步骤完成时自动提交将权限变更一并提交进 Git 历史，违反 PRD §11.3“绝不混入外部 WIP”原则。
- **问题原因**：`thread/step_commit.lua:271–277,623–643` 在工具执行完归属校验时只保存了文件内容 SHA-256 哈希，未记录文件类型/权限模式；直到 `:975` 暂存前采集完整指纹时外部权限改动早已生效。
- **详细修改建议**：
  1. 在工具写入归属确认瞬间同时记录 `stat.type` 与 Git 规范化可执行位（`100644` / `100755` / `120000`），暂存提交前比对完整指纹（内容 + 模式 + 类型），任一不符即 fail-closed 拒交并标明 `external_modification_after_tool`。
  2. 同步补充 `chmod` 与 symlink 变更的回归测试。

---

### `ARCH-09`　Reviewer 执行树与指定历史 Scope 脱节，且证据门禁未核实代码存在性
- **优先级**：**P1**
- **来源引用**：`[R1]`（F6、F7）
- **问题描述**：
  - **审查对象失真（F6）**：仓库有提交 A → B（引入 bug）→ C（已修复）。指定审查 `A..B` 时，`ReviewRun` 记为 B，但默认派发的执行 worktree 检出的是 HEAD（C），且任务包只给了 ref 名称和路径列表、未附真实 diff 补丁，同时只读工具默认仅有 `read/grep/find/ls`（无法跑 `git show/diff`），导致 Reviewer 实际读到的是 C 的代码。
  - **虚构证据过检（F7）**：模型输出 `ghost.lua:999` 只要满足正则格式就通过了 `review/reviewer.lua:159–161,214–225` 的证据校验；`Finding` 存入第 999 行，而落成 Comment 时被 `comments/store.lua:74,98–107` 静默截断为第 1 行并标为 `anchored`。
- **问题原因**：`subagents/workspace_select.lua:528` 始终从 `HEAD` 创建 worktree 而非 `scope.head_ref`；证据校验停留在字符串语法检查，未对照目标 Git tree/快照核验文件与行号真实性。
- **详细修改建议**：
  1. **固定审查输入**：审查 ref-to-ref scope（如 `A..B`）时，优先将只读 worktree 直接检出在 `scope.head_ref`（或由宿主导出 `base_ref..head_ref` 的可读 unified diff 与变更文件快照放入受控 artifact 传给 Reviewer），超预算时明确列出未覆盖文件清单。历史、未提交快照与增量复审共享同一套语义。
  2. **强化证据落库核验**：`land_findings` 落成正式 Finding/Comment 前，对照目标 `scope`（`base_ref` 或 `head_ref`/快照）校验 `file` 真实存在且 `range.start_line..end_line` 在该文件实际总行数内；无法核实的条目降级收入 `dropped_observations`（待核实），严禁截断行号伪装成 `anchored` 正式评论。

---

### `ARCH-10`　`ReviewRun` 崩溃恢复保留 `running` 状态导致卡死
- **优先级**：**P1**
- **来源引用**：`[R2]`（经本次源码核验 `review/run_store.lua:622` 确认）
- **问题描述**：Neovim 异常退出或重启后，进行中的 `ReviewRun` 从 `.pide/reviews.json` 恢复时状态依然保持 `running`，导致该 Run 永远停留在运行态，无法重跑或作为已完成 Run 触发返工/增量复审。
- **问题原因**：`lua/pide/review/run_store.lua:622` 写为 `status = M.VALID_RUN_STATUSES[raw.status] and raw.status or "failed"`，因 `"running"` 属于合法枚举值而原样保留，未像 `thread/init.lua:1089` 或 `subagents/runs.lua` 那样在离线恢复时将残留活跃态归一为终态。
- **详细修改建议**：
  1. 在 `review/run_store.lua` 恢复阶段，将所有磁盘上状态为 `"running"` 的历史 `ReviewRun` 核对其绑定的 `run_id`（若对应 subagent run 已非 `detached_running` 或不存在），统一归一为 `"failed"`（或 `"interrupted"`）并标记 `recovered_incomplete = true`，落盘持久化。
  2. 补充 `reviews.json` 崩溃恢复回归测试。

---

### `ARCH-11`　PR 预览授权未绑定当前提交与树状态
- **优先级**：**P1**
- **来源引用**：`[R1]`（F11）
- **问题描述**：打开 `:PidePrCreate` 预览浮窗后，用户在本地新增提交并制造未提交修改（此时新 preflight 已报 `dirty_tree`），再回到原预览浮窗点击确认授权，仍会使用旧预检直接执行 `git push` 和 `gh pr create`。
- **问题原因**：`pr/init.lua:116–117,149–171,258–268` 将打开预览时的 `pf` 闭包直接传给 `M.submit`，提交时跳过重新 preflight；且 `pr/gh.lua:319–325` 按分支名而非确认过的 commit SHA 推送。
- **详细修改建议**：
  1. 预览阶段记录授权锚点快照：`{ repo, remote, branch, base_ref, head_sha, preview_rev }`。
  2. 在 `M.submit` 执行 `push` / `pr_create` 前强制**实时重跑 preflight**，并校验当前 `HEAD == authorized_head_sha`、工作区干净、remote/分支一致；若发生任何变化，立即拦截写入并提示重新生成预览（旧授权作废）。

---

### `ARCH-12`　Subagent 派发能力错配与 UI 嵌套派发绕过 `max_depth` 限制
- **优先级**：**P1**
- **来源引用**：`[R1][R3]`（`[R1]` F10）
- **问题描述**：
  - **UI 暴露不支持模式**（`[R1][R3]`）：`ui/subagent_create.lua` 提供 `fork`/`compact`，但 `subagents/native.lua:625,838` 仅支持 `fresh`。
  - **嵌套派发绕过递归深度限制（F10）**（`[R1]`）：配置 `max_depth = 1`，通过 `:PideSubagent` 浮窗在子代理 Thread 中连续再派生子代理，三层记录全部被记成 `depth = 1`、`parent_run_id = nil`，硬上限形同虚设。
  - **skills 仅靠提示词软约束**（`[R1]`）：`subagents/native.lua:268–270,684–698` 将 `skills` 列表拼入 prompt 而未通过 CLI 标志硬隔离。
- **问题原因**：`ui/subagent_create.lua:1378–1406` 只传了 `parent_thread_id`，未传递父 Thread 绑定的 `run_id` 或派生深度；`subagents/limits.lua:87–115` 仅根据显式 `parent_run_id` / `depth` 计算，而单测 `tests/test_subagents.lua:3068–3091` 手动传了 `parent_run_id` 掩盖了 UI 链路断层。
- **详细修改建议**：
  1. 在 `ui/subagent_create.lua` 及所有派生入口（普通创建、comment fan-out、Review finding、Plan item）统一从父 Thread（`parent_th.run_id` 及祖先链）推导真实的 `parent_run_id` 与 `depth` 并传给 `subagents.spawn`。
  2. 在 `subagents/limits.lua` 增加兜底防线：当调用方仅传 `parent_thread_id` 时，也反向查 `runs` 索引寻找 `child_thread_id == parent_thread_id` 的历史 run 来计算真实深度。
  3. 按 `capabilities().optional.context_modes` 过滤 UI 选项，并在文档中如实说明 `skills` 属于 prompt 约束、`tools`/`exclude_tools`/`extensions` 属于 CLI 硬约束。

---

### `ARCH-13`　`.pide/` 临时文件通配清理误删证据，无效 `ws_id` 静默回退当前工作区
- **优先级**：**P1**
- **来源引用**：`[R1]`（F5、架构判断 #3）
- **问题描述**：
  - 打开工作区时 `workspace/storage.lua:16–35,299` 递归删除 `.pide/` 下所有含 `.tmp.` 或以 `.tmp` 结尾的文件，实测正式文件 `.pide/artifacts/load.tmp.report.md` 被无声删除；同理 `background/supervisor.lua:747–750` 恢复日志裁剪前也未核对真实路径归属（静态风险）。
  - `thread/init.lua:365`、`background/supervisor.lua:397`、`pr/init.lua:104,238` 普遍写为 `ws_id and workspace.get(ws_id) or workspace.current()`，传入**无效/已关闭的 `ws_id`** 时静默回退到当前工作区执行写操作（实测无效 ID 在当前工作区建了线程）。
- **问题原因**：临时文件匹配规则未与 `workspace/fs.lua:82` 实际生成的精确格式（`.<name>.<pid>-<token>.tmp`）对齐；工作区参数解析缺少统一 helper，把“省略 `ws_id`”和“传入非法 `ws_id`”混为一谈。
- **详细修改建议**：
  1. 收窄 `workspace/storage.lua` 临时文件清理规则：仅清理严格匹配 `fs.write_file_atomic` 生成后缀格式（带 `.pide-atomic-` 前缀或精确 pid/token 模式）且位于顶层/已知 store 路径的残留文件，绝不递归误伤 `artifacts/` 用户产出；`background` 裁剪前校验 `log_path` 位于 `.pide/background/` 内且非符号链接越界。
  2. 在 `workspace` 暴露统一解析函数 `workspace.resolve(ws_id)`：`ws_id == nil` 时返回 `current()`；`ws_id ~= nil` 但查找不到时**一律显式返回 `nil, "unknown workspace"`**，全仓写入口统一切换。

---

### `ARCH-14`　`ui/floats.lua` 浮窗句柄表清理变量名笔误
- **优先级**：**P1**
- **来源引用**：`[R3]`
- **问题描述**：`lua/pide/ui/floats.lua:51–57` 的 `remove_handle` 中写成 `if #list == 0 then handles_by_tab[tab] = nil end`，其中 `list` 是文件顶部引入的 `require("pide.ui.list")` 模块表（键值表，`#list` 恒为 0），本意应为 `if #handles == 0`。同一 Tabpage 存在多个浮窗时，关闭任一浮窗就会抹掉该 Tab 的全部跟踪记录，导致 `TabClosed` 无法清理其余浮窗。
- **问题原因**：重构变量名（`list` → `handles`）时遗漏一处，且单测未覆盖同 Tab 双浮窗关闭其一后关 Tab 的场景。
- **详细修改建议**：立即将 `lua/pide/ui/floats.lua:55` 的 `#list` 改为 `#handles`，并在 `tests/test_keys_nav_floats.lua` 补充同 Tab 多浮窗生命周期回归测试。

---

### `ARCH-15`　模块膨胀、门禁局部盲区与共享封装/契约分散
- **优先级**：**P2**
- **来源引用**：`[R1][R2][R3]`
- **问题描述**：
  - **上帝模块与巨文件**（`[R1][R2][R3]`）：阶段一/二生产代码已达 56,395 行（114 文件），超过 1,000 行的文件达 **10 个**，600 行以上超 30 个；其中 `thread/init.lua` 高达 **1,932 行 / 63 个公开函数**，`ui/subagent_create.lua` 1,826 行（`open_form` 单函数 ~960 行），`review/session.lua` 1,428 行。
  - **门禁盲区与文档失准**（`[R2]`）：`tests/arch_guard.lua:399` 的 `src.domain ~= "L4"` 使 L4 免于层级校验，而 `AGENTS.md` 声称“L4 entry points call only `pide.pr`”与实际不符（`keys.lua`/`menus.lua`/`plugin/pide.lua` 均直调下层域）；静态扫描只识别字面量 `require`，动态 `require(var)` 可绕过检查。
  - **对象别名与隐藏副作用**（`[R2]`）：`thread.get`/`workspace.get`/`comments.get`/`subagents.get` 直接返回内部活表，`merge/init.lua` 与 `ui/init.lua` 重导出内部表；`workspace/lifecycle.lua:121` 在只读查询 `compute_git_status` 中隐式回写 `ws.branch`。
  - **重复封装与散落协议**（`[R2]`）：git/gh 执行有 4 套实现（`util.run_git`、`pr/preflight.lua`、`pr/gh.lua`、`thread/step_commit.lua`）；`.pide/` 路径、`pide-plan-patch`、`<pide-system-updates>`、`[C-` 与 `vim.b.pide_*` 契约散落多个文件；回调注入机制（组合根表、`set_open_*`、`adopt_hooks`、emitter）四种并存。
- **问题原因**：阶段二高速堆叠新功能时，各域优先追求通过静态 DAG 守卫和快速交付，未及时做域内二次抽象和公共协议沉淀。
- **详细修改建议**：
  1. 逐步拆解三大巨文件：`thread/init.lua` 下沉 `plan_lifecycle.lua` / `queue_ops.lua` / `manage.lua`（门面压回 `< 600` 行）；`ui/subagent_create.lua` 抽取表单原语到 `ui/floats.lua`（同时供 P3-1c `review/run_ui.lua` 复用）。
  2. 修正 `AGENTS.md` 对 L4 依赖的精确表述（“L4 可调全部域门面，且涉及 PR 时只调 `pide.pr` 门面，禁穿内部模块”）；在 `arch_guard.lua` 对非常量 `require(...)` 给出白名单校验（仅允许 `lua/pide/init.lua` 生命周期注册与测试白名单）。
  3. 沉淀一份 L0/域内协议常量表（buffer 变量名与 `.pide/` 相对路径）并收口 `git` 运行 helper；明确 `get()` 返回约定（文档标注只读或在关键路径返回浅/深拷贝）。

---

### `ARCH-16`　组合根注册时机、`reset_all` 写空磁盘、返工撤回不同步与小规范瑕疵
- **优先级**：**P2**
- **来源引用**：`[R1][R2][R3]`（`[R1]` F12、F13）
- **问题描述**：
  - **组合根注册时机不统一**（`[R1]`）：`thread/init.lua:275–288` 等第一次建线程才注册 `workspace.set_thread_status_provider`，而 `init.lua:46–64` 另注一套 `set_active_tasks_provider`，导致某工作区建首条线程后所有未加载工作区也切换去读空内存。
  - **`reset_all` 写空 `threads.json`（F12）**（`[R1]`）：`thread/init.lua:1921–1924` 先清空内存 `threads = {}`，随后 `workspace.reset` 关闭 store 触发旧的 `before_close` 回调（`thread/store.lua:152–159`），将空数组写回磁盘覆盖已有记录。
  - **返工撤回未同步 `ReviewRun`（F13）**（`[R1]`）：运行中 Follow-up 返工被撤回后，`ReviewRun` 仍保留旧 `rework_*` 字段；且 `review/fix_loop.lua:152–178` 显式传 `finding_ids` 时跳过打开状态过滤，已解决项可被再次派发。
  - **规范与文档细节**（`[R1][R3]`）：`README.md:183` / `doc/pide.txt:343` 把未内置实现的 `pi-subagents` 列为可选执行端；`lua/pide/ui/panel.lua:140` 存在中文注释违背 `AGENTS.md`。
- **问题原因**：`reset()` 生命周期缺乏与 `background/store.lua:152–156` 一致的回调代次失效机制；Rework 队列项未接入统一回滚回调；文档与实现迭代不同步。
- **详细修改建议**：
  1. 将 `thread_status_provider` 迁入 `lua/pide/init.lua` 组合根统一注入，并明确区分“已加载但 0 线程”与“尚未加载”。
  2. `thread/store.lua` 引入代次/失效标记（参照 `background/store.lua:152–156`），确保 `reset()` 清空内存前先注销旧 `before_close` 回调，禁止 `reset_all` 向磁盘写空表。
  3. 队列项增加 `rework_dispatch` 回滚元数据，`withdraw`/`remove`/`clear` 时同步回滚 `ReviewRun` 返工状态；`route_rework` 无论默认还是显式 `finding_ids` 均核验 finding 仍为打开态。
  4. 修正 `README.md` / `doc/pide.txt` 中 `pi-subagents`（明确仅支持检测与共存，选为 provider 时会告警回退到 `pide`）并将 `ui/panel.lua:140` 注释改为英文。

---

### `ARCH-17`　CI 缺 `make check`、`setup()` 无版本守卫、测试耗时 ~5 分钟
- **优先级**：**P2**
- **来源引用**：`[R2][R3]`
- **问题描述**：
  - `.github/workflows/ci.yml` 仅运行 `make test`（Ubuntu + Windows），**未运行 `make check`（`luacheck` + `stylua --check`）**（`[R2][R3]`）。
  - `pide.setup()` 未校验 Neovim `>= 0.12`（仅 `:checkhealth pide` 检查）（`[R2]`）。
  - `make test` 串行运行 21 个测试套件耗时约 **5 分钟**，且全部仅跑自研 `mock_pi.py`，缺少真实 Pi 契约冒烟（`[R3]`）。
- **问题原因**：测试套件高频启停 `python3 mock_pi.py` 和临时 git 仓库且未做进程级并发；CI 模板沿用早期最小配置。
- **详细修改建议**：
  1. `.github/workflows/ci.yml` 新增 `lint` job 运行 `make check`。
  2. 在 `pide.setup()` 入口增加 `vim.fn.has("nvim-0.12") == 1` 检查（低版本明确 `error` 或强告警）。
  3. 在 `Makefile` / `tests/run.lua` 支持按测试文件粒度并行运行（例如 4 路并发，每个测试文件已有独立临时目录），将全量单测压缩至 ~1 分钟内；新增手动/夜间触发的真实 `pi --mode rpc` 契约冒烟目标（如 `make test-live-pi`）。

---

## 四、阶段三实施计划评审（`doc/plans/phase3.md`）

**三方一致认可并建议保留的约束**：明确 5 条非目标（不做 ACP、Spec Graph、内置 Skills、Scratch Workspace、`pi-subagents` adapter），聚焦 Pi 单后端闭环；坚持不新增顶层域、保持 `arch_guard` DAG 并由 L4 `init.lua` 注入跨层回调；拆分 9 个独立子模块避免继续堆积巨文件；PR 状态默认单次拉取、Watch 显式开启、全部写操作 Fail-Closed、CI green ≠ 可 merge 独立核查、Default/External 永不自动 Settled（`[R1][R2][R3]`）。

---

### `P3-01`　缺少前置加固批次（P3-0），全局不变量 #3 与现状直接冲突
- **优先级**：**P0**
- **来源引用**：`[R1][R2][R3]`
- **问题描述**：
  - 计划直接从 P3-1 新功能开干，把「全局不变量 #3（tabline/winbar 渲染路径永不执行同步外部命令）」当作已有前提，但当前 `tabline.render()` 每次重绘就在同步跑 4–6 个 `git` 进程（`ARCH-03`），P3-4a 还要继续往 tabline 挂 PR 徽章。
  - 同时，阶段一/二已实测确认的重开丢历史（`ARCH-01`）、同名仓跨区误回滚（`ARCH-02`）、真实 Pi RPC 协议偏离（`ARCH-04`）、队列重复执行（`ARCH-05`）、评论丢最终答复（`ARCH-06`）、ReviewRun 崩溃卡死（`ARCH-10`）均未纳入前置阻塞任务。
- **问题原因**：阶段三计划默认“阶段一/二基线已完全稳固”，仅针对表层缺口做增量规划，未做真机与边界回归审计。
- **详细修改建议**：在 `phase3.md` 最前方正式增设 **批次零（P3-0：底座加固与真机对齐）**，将 `ARCH-01 ~ ARCH-10`、`ARCH-14` 及 `UX-01`（Day-0 入口 + Thread 返回键）列为硬前置放行门禁，全部通过双进程与失败注入回归后再开 P3-1 ~ P3-4 用户入口。

---

### `P3-02`　P3-2（Extension UI）字段契约与真实 Pi 协议不符，且未解决并发/超时/焦点冲突
- **优先级**：**P0**
- **来源引用**：`[R1][R2][R3]`（三方强共识）
- **问题描述**：
  - **非阻塞方法字段名错误**（`[R1][R3]`）：`phase3.md` P3-2a / D5 使用了猜测字段 `level`（`info/warn/error`）、`key`/`value`；而真实 Pi 1.10.0（`rpc-extension-ui.md`）实际载荷为：
    - `notify`：`notifyType`（`"info" | "warning" | "error"`）+ `message`
    - `setStatus`：`statusKey` + `statusText`（省略/nil 清除）
    - `setWidget`：`widgetKey` + `widgetLines`（`string[]`）+ `widgetPlacement`（`"aboveEditor" | "belowEditor"`）
    - `set_editor_text`：`text`（非 `value`）
    - `select`：主格式为 `options: string[]`（可兼容对象）
    - 4 类 Dialog 均带可选 `timeout`（ms），Pi 端超时自动 resolve 且不发取消事件。
  - **同 Thread 并发与 5s 同步超时缺陷**（`[R1]`）：实测真实 Pi 扩展在同 Thread 同时发 A/B 两个 confirm 且超时 >5s 时，单个 `th.pending_ui_request` 覆盖丢失 A、`runtime.lua:522` 的 5s `call_sync("prompt")` 超时把 Thread 置为 `failed`、且关闭浮窗不等于终结扩展等待。
  - **焦点与草稿覆盖细节冲突**（`[R1]`）：“在屏幕可见”不等于“用户正在操作该窗”（用户在另一分屏 Insert 写代码时自动抢焦点会打断输入）；`set_editor_text` 的 `force` 与不覆盖用户草稿需统一。
  - **`mock_pi.py` 字段偏差**（`[R1][R2]`）：现有 `mock_pi.py` 通知发的是 `title`/`message`、input 用的是 `default` 而非 `prefill`，不能验证真实协议。
- **问题原因**：编写 P3-2 契约时仅参考了 `mock_pi.py` 与推测字段，未先抓取真实 Pi 1.10.0 RPC 帧；且仅考虑了多 Thread 并发，忽略了同 Thread 多请求并发与同步 `prompt` 超时耦合。
- **详细修改建议**：
  1. 立即按上述真实 Pi 1.10.0 字段表修订 `phase3.md` P3-2a / D5 契约与 `tests/mock_pi.py`（直接存入脱敏真实 Pi 帧作为测试 fixture）。
  2. 将 `th.pending_ui_request` 升级为**按 `(thread_id, run_gen, request_id)` 追踪的请求队列**，响应前严格核验三元组，确保反序响应、超时、Stop、新消息覆盖或进程重启后旧响应绝不误投新请求；超时由后续 `turn_start`/`message_update`/`agent_end`/`agent_settled` 触发静默关窗且不补发迟到 response。
  3. 解耦 `prompt` 发送与用户响应耗时（改异步发送），不再 5s 超时转 `failed`。
  4. 细化弹出条件：仅当该 Thread 窗口可见 **且** 用户当前不在其他编辑窗 Insert 模式时才自动聚焦弹出，否则仅更新 `[Needs input]` 徽章与通知；`set_editor_text` 遇到已有未保存草稿时提供非破坏性对比/采纳提示。

---

### `P3-03`　新配置项注入链路与 `pr.setup` 调用在计划中缺失
- **优先级**：**P0**
- **来源引用**：`[R2]`
- **问题描述**：
  - `phase3.md` 契约 #6 新增 `workspace.settled_idle_days` 与 `pr.watch_interval_ms` / `pr.media_uploader`，但 `lua/pide/config.lua` 目前仅定义了 `agent`、`keys`、`subagents`、`background`、`plans` 五个配置段，不存在 `workspace` 与 `pr` 段（也没有对应校验器）。
  - `lua/pide/init.lua:129` 注册 `pr` 域时写为 `register_module("pr", "pide.pr")`，**没有传 `enable = function(m, cfg) m.setup(cfg.pr) end`**，导致即使在 `config.lua` 加了字段也永远无法注入 `pr`（`workspace` 同样需要注入 `cfg.workspace`）。
- **问题原因**：计划只列出了新配置 schema，遗漏了 L0 `config.lua` 默认值/校验器与 L4 `init.lua` 组合根注入及 `reset_all` 清理的落地改动点。
- **详细修改建议**：在 P3-4a 与 P3-4d 任务中明确补列：
  1. `lua/pide/config.lua` 新增 `workspace`（校验 `settled_idle_days` 为正数或 `false`）与 `pr`（校验 `watch_interval_ms >= 5000`、`media_uploader` 为 `nil | function | string[]`）两个配置段与校验函数。
  2. `lua/pide/init.lua` 在 `register_module("workspace", ...)` 与 `register_module("pr", ...)` 的 `enable` 钩子中分别调用 `m.setup(cfg.workspace)` / `m.setup(cfg.pr)`，并确保 `reset_all` 完整重置状态与注入回调。

---

### `P3-04`　PR 远端 Review Comments 导入缺 `comments/` Schema 扩展与 GraphQL 定型
- **优先级**：**P0**
- **来源引用**：`[R1][R2][R3]`
- **问题描述**：
  - **存储 schema 与状态机不兼容**（`[R1][R2]`）：P3-4b 要求将远端评论按 `origin = "pr_review"` 与 `pr_comment_id` 去重导入为本地 `[C-<id>]`；但当前 `comments/state.lua:563` 的 `create_reviewer_finding` 硬编码 `origin = "reviewer"`、`comments/store.lua:196,320` 序列化白名单无 `pr_comment_id`/`pr_thread_id`/`remote_resolved` 字段、`comments/protocol.lua:154` 仅对 `origin == "reviewer"` 做上下文特判；更重要的是 `comments/state.lua:363–380` 规定 `sent + pending` 且无追问草稿时**不可勾选批量发送**，导入后用户如何把 PR 评论直接发给 Thread 处理在计划中出现断层。
  - **API 选型误导**（`[R1][R3]`）：计划风险 #3 提出“优先 `gh pr view --json reviews,comments`”，但该命令只返回顶层 PR issue comments 与 review summary，**拿不到行级 Review Threads 及 `isResolved`**。
- **问题原因**：误以为可直接复用 `create_reviewer_finding` 与 `gh pr view`，未核查 `comments/store.lua` 持久化白名单、`is_sendable` 状态机及 GitHub API 数据结构差异。
- **详细修改建议**：
  1. 在 `comments/` 显式扩展通用外部 Finding 构造函数（支持 `origin = "reviewer" | "pr_review"`、持久化 `pr_comment_id` / `pr_thread_id` / `pr_url` / `remote_side` 到 `comments/store.lua` 白名单，并在 `comments/protocol.lua` 将上下文特判放宽为外部来源）。
  2. 明确导入后的派发路径：要么支持在 Dock 通过 `a`（dispatch subagent / fan-out）直接把 `pr_review` finding 派给修复子代理/原 Thread（参照现有 Reviewer finding 机制），要么明确提示“按 `e` 追加指令后批量发送”，本地 Resolved 与远端回复/resolve 严格分开二次授权。
  3. 直接定型为 **`gh api graphql`** 查询 `pullRequest.reviewThreads`（带游标分页，取 `id`、`isResolved`、`path`、`line`、`originalLine`、`diffSide`、`comments` 列表），明确处理只读/权限不足与跨 fork PR 降级。

---

### `P3-05`　D12 Workspace Settled 展示模型与现有单工作区 Tabline 矛盾且规则不统一
- **优先级**：**P1**
- **来源引用**：`[R1][R2][R3]`
- **问题描述**：
  - **展示矛盾**（`[R3]`）：D12 要求 Settled 工作区“在 tabline 折叠/降噪展示并可一键恢复”，但现有 `ui/tabline.lua:680–689` **只渲染当前 Workspace 的 buffer 页签**，不列出其他 Workspace。保留 Tabpage 则仍在 `gt` 循环中无法降噪；隐藏 Tabpage 则从 tabline 彻底消失无法看到。
  - **条件口径不一致**（`[R1]`）：`phase3.md:78–82` 只在“空闲超期”条件里排除脏树，`:214,374` 则对全部自动 Settled 路径（含 PR merged）要求干净；PRD §4.4 监听的再激活信号（文件变化、终端活动）比计划 `:215` 宽；且未明确“手动恢复后收到旧 `MERGED` 状态快照时不得立刻再次自动 Settled”。
  - **持久化升级与钩子缺失**（`[R2]`）：`workspace/lifecycle.lua:44–51` 无 schema version 字段，旧 `workspace.json` 缺少默认值迁移；`persist_meta` 为读-改-写，Settled 字段必须并入同一路径；目前 `workspace/` 无自己的 `BufWritePost` 活动钩子（仅有 `buffer_guard.lua:126`）。
- **问题原因**：设计 Settled 时沿用了概念层“类似浏览器 Tab 分组折叠”的想象，未对照 Neovim 单行 tabline 的真实渲染逻辑，也未写全状态优先级表。
- **详细修改建议**：
  1. 明确 Settled 的 UI 呈现：Settled 保留可逆标记，可选择隐藏其 Tabpage（实现真正 `gt` 降噪），并配套提供 `:PideWorkspaces`（或 Left Nav `Threads ⇄ Workspaces` 切页）集中展示 Active / Settled / Archived 状态与一键切换/恢复。
  2. 统一所有自动 Settled 门禁优先级：只读 / Default / External / 活跃任务 / 脏工作区 / 未保存 `[+]` buffer / 未推送提交 / **用户最近手动恢复（记录 `manual_reactivated_at` 免疫同一次 PR 终态事件）** 均阻止自动 Settled。
  3. 明确旧 `workspace.json` 默认值（`settled = false`、`last_activity_at = 文件 mtime 或打开时间`），统一通过 `lifecycle.persist_meta` 落盘，并在 `workspace/settled.lua` 注册专属 `BufWritePost` 节流活动追踪。

---

### `P3-06`　P3-3（Queue / Thread 删除 / Composer 引用）多处语义冲突与键位陷阱
- **优先级**：**P1**
- **来源引用**：`[R1][R2][R3]`
- **问题描述**：
  - **Queue 删除 vs 撤回的回滚冲突**（`[R1][R2]`）：D6 要求 `remove_queue_item` 不回填 `composer_draft`，但现有 `thread/queue.lua:332–370` 的 `rollback_items` 无条件写回 `composer_draft`；且计划假设 `resync_client` 可靠对账已被 `ARCH-05` 证伪。
  - **Composer `<C-x>f/b/d/g` 与 Vim 原生 Insert 补全冲突**（`[R3]`）：Insert 模式下 `<C-x><C-f>` / `<C-x><C-d>` 是 Vim 原生补全前缀，且 `composer_send_fallback` 默认占用 `<C-x><CR>`，强绑 `<C-x>f/b/d/g/r` 会破坏原生补全并引发 `timeoutlen` 卡顿。
  - **Composer 引用的展开、快照时机与展示未定义**（`[R1][R3]`）：`thread/runtime.lua:501–509` 与 `thread/queue.lua:431–442` 存在两处拼装发送文本的逻辑；计划未定 `git:diff` / `diagnostics` 是“选择时快照”还是“发送时现采”，未定发送后清空 `composer_refs`，也未规定 12KB 上下文块如何在 transcript 中避免刷屏。
  - **Thread 删除缺级联清理与跨区引用检查**（`[R1][R3]`）：`phase3.md:60–61` 与 `:170` 对 session 文件引用检查范围前后不一（同区 vs 全部）；删除当前正在显示的 Thread 时未说明如何安全解 `winfixbuf` 切换窗口；未处理 Comment `target_thread_id` / `ReviewRun.thread_id` / Background 任务悬空引用。
  - **继续向 1,932 行的 `thread/init.lua` 追加 6 个 API**（`[R2][R3]`）。
- **问题原因**：P3-3 涉及多处历史遗留代码（`composer_refs` 自阶段一仅存未用、`rollback_items` 单语义），未逐一核对现有实现细节与 Vim 原生键位。
- **详细修改建议**：
  1. 先修复 `ARCH-05`（远端队列确认机制），并将 `thread/queue.lua` 的 `rollback_items` 参数化（`restore_draft = true | false`），同时覆盖评论、Reviewer 返工与 Plan Nudge 的回滚元数据。
  2. 将 Composer 上下文插入键改为 **Normal 模式局部键**（如 `a` 或 `g@` 打开统一上下文选择器）+ `⋯` 菜单（可选 Insert `@` 触发），**严禁占用 Insert `<C-x>`**。
  3. 抽出统一的 `build_outbound_prompt()`（供 `runtime.lua` 与 `queue.lua` 共用）：明确默认“发送时采集并在入队时冻结快照”（防止重放时悄悄换新内容），发送成功后清空 `th.composer_refs`，并在 transcript 中折叠展示上下文摘要（不把 12KB 原文直接灌进聊天流）。
  4. `thread.delete` 优先支持软归档/隐藏；物理删除时严格按顺序：停活跃进程 → 解 `winfixbuf` 切主窗到上一有效页签 → 清理 tabline 与 scratch buffer → Comment/Dock 遇到已删 `target_thread_id` 自动降级提示并回退 Active Thread；无法证明全仓/跨区无谱系引用时**永远保留磁盘 session JSONL**。
  5. 同步将 `thread.rename` 透传至 Pi `set_session_name`（活客户端时），并将新增 Queue/Thread 管理拆分到 `thread/queue_ops.lua` 与 `thread/manage.lua`。

---

### `P3-07`　P3-1（AI Reviewer 闭环）缺顺序约束、复审需求快照、空态策略与测试漏项
- **优先级**：**P1**
- **来源引用**：`[R1][R2][R3]`
- **问题描述**：
  - **执行顺序约束未写明**（`[R2]`）：`review/run_store.lua:184–196` 在 `axes.spec == true` 且 `requirement == nil` 时立即报错，必须保证 `resolve_requirement_fallback` **先于** `create_review_run` 执行。
  - **空工作区无 Thread 与候选需求不可信**（`[R1]`）：`review/reviewer.lua:871–898` 无显式 Thread 时硬取第一条、无 Thread 直接报错；且 Workspace `initial_prompt` 或旧 Plan 可能已不代表本次任务，自动发现只能作候选并需在浮窗明示原文与修订允许修改或关闭 Spec。
  - **增量复审可能丢失首次完整需求文本**（`[R1]`）：`review/run.lua:159–175` 只存 requirement 引用，`review/fix_loop.lua:1081–1095` 依赖新调用传入 `requirement_text`，复审可能无法复现首次审查基线。
  - **键位迁移测试与文档漏项 + 巨型浮窗风险**（`[R2][R3]`）：计划漏列了 `tests/test_plans.lua:602`（`assert(#keys.LEADER_ITEMS == 11)`）、`tests/test_comment_dock.lua:51`（`keys.dispatch_key("r")`）、`keys.lua:1` 与 `ui/nav.lua:1` 头部注释；且 `review/run_ui.lua` 若直接照抄 `ui/subagent_create.lua`（1,826 行）会再造一个巨型表单模块。
- **问题原因**：未完整 `rg` 键位引用点；未走查“刚开仓库无任何 Thread 直接跑 `:PideReviewRun`”与“二次增量复审”两个场景。
- **详细修改建议**：
  1. 在 `start_reviewer_run` 最前执行 `resolve_requirement_fallback`，再传入 `create_review_run`；无 Thread 时支持自动创建或让用户在启动浮窗选择承载/返工目标 Thread。
  2. 将 `ReviewRun` 启动时确认过的需求快照文本（或稳定 plan revision + hash）随 `ReviewRun` 持久化，增量复审默认原样沿用，切换需求时显式提示。
  3. 先在 `ui/floats.lua` 抽出一套通用轻量多字段表单 helper，再实现 `review/run_ui.lua`（控制在 ~400 行以内）。
  4. 同步更新 `tests/test_plans.lua:602`、`tests/test_comment_dock.lua:51`、`keys.lua:1`、`ui/nav.lua:1` 及 `README.md` / `doc/pide.txt`。

---

### `P3-08`　P3-4（PR 生命周期）存在缓存键缺陷、授权竞态、外链冲突与注入风险
- **优先级**：**P1**
- **来源引用**：`[R1][R2][R3]`
- **问题描述**：
  - **缓存键仅有 `ws_id` 易串状态**（`[R1]`）：同一 worktree 可切分支、换远端或同分支重开 PR；若只按 `ws_id` 缓存与 single-flight，旧分支的慢返回会覆盖新分支状态，甚至误触发 Settled。
  - **Merge 授权缺少远端提交绑定**（`[R1]`）：从用户打开确认浮窗到确认执行之间，远端分支可能被他人推送新提交；计划未区分“直接合并 / 进入 Merge Queue / 请求受理”，也未明确哪些检查项是硬阻断 vs 警告确认。
  - **`pr/body.lua` 相对路径校验与 HTTPS 媒体上传冲突**（`[R2]`）：`pr/body.lua:63–71` 强制 `media` 必须为 workspace 内相对路径，若不放宽将拒绝 P3-4c 上传返回的 `https://` URL。
  - **外部命令模板安全风险与多编辑器 `:PideSend` 路由**（`[R2][R3]`）：`pr.media_uploader` 支持外部命令模板 `string[]`，需防止经 shell 拼接导致文件名命令注入；`pr/preview.lua` 的单活动编辑态被 create 和 update 共用，且 `:PideSend` 需有序区分 Comment / Merge / PR / Extension UI 四类活跃编辑器。
- **问题原因**：PR 生命周期横跨本地 Git 与远端 GitHub 异步状态，缺少对“分支切换竞态”和“远端 HEAD 漂移”的显式建模，且未对照 `pr/body.lua` 既有约束。
- **详细修改建议**：
  1. `pr/status.lua` 缓存记录绑定完整身份 `{ repo, branch, head_sha, pr_number }`：异步回调到达时校验当前 worktree 仍处于同分支/同仓库，过期响应直接丢弃；清晰区分 `unknown / no_pr / no_checks / pending / failing / passing` 六种状态，手动刷新支持 `force = true` 绕过 TTL。
  2. `pr.merge` 执行前实时复核远端 HEAD SHA 并向 `gh pr merge` 传递 **`--match-head-commit <sha>`**；明文划分硬阻断（脏树、未推送、冲突、draft、HEAD 漂移）与可确认警告（未解决本地评论/远端 threads/非绿 checks）；`delete_remote_branch` 必须明确展示目标仓库与分支并确认无未合并新提交；`sync_base` 遇冲突保留现场不自动 `git merge --abort`。
  3. 扩展 `pr/body.lua` 媒体标准化逻辑，同时允许仓库相对路径与经校验的 `https://` 外链；`pr/media.lua` 执行命令模板时严格走 `process.spawn` 直接 argv 占位符替换（如 `{path}`），禁止经 shell 拼接并设超时。
  4. 为 `pr/preview.lua`、`ui/extension_ui.lua` 等浮窗建立清晰的 `:PideSend` 焦点优先路由（按当前聚焦 buffer/win 精确匹配，而非盲目顺序试探）。

---

### `P3-09`　阶段三批次粒度、依赖重排、`health.lua` 与文档微调
- **优先级**：**P2**
- **来源引用**：`[R1][R2][R3]`
- **问题描述**：
  - **批次依赖与 P3-4 体量过大**（`[R1][R3]`）：`phase3.md:394` 称 P3-1/2/3 无硬阻塞可并行，但实际上 P3-3a 队列重同步与 P3-2 取消/恢复共用运行时路径，P3-4 塞入了只读状态、Review Comments、CI 排障、全部高危写操作、外链上传和 Settled，范围过大。
  - **细节偏差**（`[R2]`）：`lua/pide/health.lua` 缺少对 `gh` CLI、认证状态与新配置段的检查；`phase3.md` 高估了 `tests/mock_pi.py` 的改造量（`NEEDS_INPUT` / `UI_DIALOG` / `clear_queue` / `extension_ui_response` 均已存在，只需对齐字段名），并误称 `transport_pi.lua` 做了入站 `extension_ui_request` 解析（实际入站在 `thread/runtime.lua` 与 `subagents/native.lua`）。
- **问题原因**：批次划分按模块归属而非风险等级与依赖拓扑切分。
- **详细修改建议**：
  1. 按风险与依赖重新编排阶段三批次（见下方第五部分总路线图），将 P3-4 拆为 **P3-4A（只读 PR/CI 状态 + Settled + Review Comments 读取/CI 排障）** 与 **P3-4B（授权写操作：sync/update/ready/merge/删分支/媒体上传）**，外链上传可独立授权或按需后置。
  2. 在 `lua/pide/health.lua` 增加 `gh` CLI 可用性与认证状态检查。
  3. 修正 `phase3.md` 中关于 `transport_pi.lua` 和 `mock_pi.py` 现状的描述。

---

## 五、综合修订执行路线图

综合三份评审意见，建议将后续开发调整为以下 **6 个有序里程碑**（每批独立合入、均需 `make check` + `make test` 全绿）：

| 阶段 | 主题 | 涵盖解决的问题编号 | 放行验收门槛 |
| :---: | --- | --- | --- |
| **P3-0** | **底座加固与真机 Pi 对齐** | `ARCH-01`, `ARCH-02`, `ARCH-03`, `ARCH-04`, `ARCH-05`, `ARCH-06`, `ARCH-10`, `ARCH-13`, `ARCH-14`, `UX-01`, `ARCH-17` | ① 独立双进程重开零覆盖；② 同名双仓反序撤回零串写；③ `_render_tabline()` 10 次触发 **0** 外部进程；④ 真实 Pi 1.10.0 跑通 `agent_settled` / 异步 `compact` / 多工具轮评论回写；⑤ 空仓库启动引导与 Thread 键盘返回畅通；⑥ CI 增加 `make check`。 |
| **P3-1（原 P3-2 提前）** | **通用 Extension UI 闭环** | `P3-02`, `ARCH-04`（扩展段） | ① 按真实 Pi `rpc-extension-ui.md` 字段（`notifyType` / `statusKey` / `widgetLines` / `text` / `timeout`）对齐 `mock_pi.py` 与实现；② 同 Thread 并发 A/B 确认、反序响应、>5s 等待、超时与切换 Thread 零错投；③ 后台高危子代理绝不抢代码 Insert 焦点。 |
| **P3-2（原 P3-1）** | **AI Reviewer 交互闭环** | `ARCH-09`, `ARCH-12`, `P3-07`, `UX-03`, `UX-04` | ① 历史 `A..B` 审查真实检出 B/提供准确 diff 且虚构 `ghost.lua:999` 被门禁拦截；② Fallback 先于 `create_review_run` 且持久化需求快照供复审沿用；③ 轻量表单浮窗复用（不再造千行浮窗）；④ 拍板 `<leader>a` 键位并同步全部测试与文档。 |
| **P3-3** | **Queue / Thread / Composer 补齐 + Plan 统一治理** | `ARCH-07`, `ARCH-08`, `ARCH-15`, `ARCH-16`, `P3-06` | ① `apply_plan_patch` 接入统一 `plan_lifecycle` 且 `chmod` 不再混入自动提交；② 队列删除（不回填）/ 撤回（回填）/ 改道均经远端确认且 `queue.system` 零破坏；③ Composer 上下文引用避开 Insert `<C-x>` 并统一发送构造；④ Thread 删除级联安全且保护共享谱系 JSONL；⑤ `thread/init.lua` 拆薄。 |
| **P3-4A** | **PR 只读状态、Review Comments、CI 排障与 Workspace Settled** | `P3-03`, `P3-04`, `P3-05`, `REQ-01` | ① `config.lua` + `init.lua` 完整配置注入；② `pr/status.lua` 按 `{repo, branch, head_sha, pr_number}` 缓存与显式 Watch；③ `gh api graphql` 拉取 `reviewThreads` 并扩展 `comments/` schema 去重导入；④ Settled 生命周期 + `:PideWorkspaces` 总览视图解决降噪与一键恢复。 |
| **P3-4B** | **PR 授权写操作、安全外链上传与文档收口** | `ARCH-11`, `P3-08`, `P3-09`, `REQ-04`, `REQ-05`, `UX-02` | ① 所有 PR 写操作实时重跑 preflight，Merge 绑定 `--match-head-commit`；② `pr/body.lua` 放行校验后 HTTPS 外链且命令模板无 shell 注入；③ `health.lua` 增 `gh` 检查；④ 同步更新 `doc/prd.md`、`README.md`、`doc/pide.txt` 并明确处理 `doc/ui.html` 定位；⑤ 完成真实 GitHub 仓库端到端验收。 |

---

## 附录：源码交叉核验注记

在汇总 `[R1]`、`[R2]`、`[R3]` 并回查仓库源码时，发现原始评审中存在两处细微偏差，特此注明以免后续返工：

1. **关于 `merge/handoff.lua` 缺少测试（原见 `[R2]` §3.3）**：经查 `tests/test_workspace.lua:880–1390`，`merge.handoff_to_worktree` 与 `merge.request_side_workspace` 实际已有 9 条完整测试（覆盖六要素交接、merged Thread 抽取、cancel/fail-closed 拒绝与审批后执行），并非无测试覆盖。
2. **关于 `tests/test_subagents.lua:891,901` 动态 `require` 穿透封闭域（原见 `[R2]` §3.3）**：经查该循环仅遍历 `{"workspace","background","subagents","thread","ui","comments","review","merge","pr","menus","keys"}` 全部公开门面，实际**并未穿透任何封闭域内部模块**；但 `tests/arch_guard.lua` 对动态 `require(expr)` 缺乏静态识别确为真实盲区，已按此准确归入 `ARCH-15`。
