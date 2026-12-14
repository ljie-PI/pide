# pide 产品需求文档

- **文档状态**：Draft
- **产品名称**：pide.nvim
- **产品形态**：Neovim 0.12+ 原生 Agentic IDE（交互规格原型见 [`doc/ui.html`](./ui.html)）
- **主要 Agent**：Pi coding agent
- **扩展方向**：通过统一能力模型兼容支持 ACP 的其他 Agent
- **需求基线**：覆盖项目管理、隔离工作区、Agent 会话、规划、审查与交付的完整开发闭环，并提供代码、Diff、Plan 评论以及 Thread 分叉与合并等 Neovim 原生工作流
- **交付策略**：分三个阶段实现；下文描述完整产品行为，阶段表界定各期交付范围

---

## 1. Overview：产品形态与交付阶段

### 1.1 产品形态

pide 是一个以 Neovim 为中心的 Agentic IDE：用户从需求、Spec 或 issue 出发，在隔离 Workspace 中组织多个 Agent Threads，通过代码、Diff 与 Plan 评论驱动修改，利用 Fork、子代理和 Merge 并行探索方案，再以真实验证证据完成 Review、项目知识更新和 PR 交付。

代码始终是工作中心。右侧评论侧边栏提供轻量摘要，主区域承载原文、完整评论、Thread、Diff 与计划；Workspace 隔离代码修改，Thread Merge 只整理上下文和结论，不隐式合并代码。Pi 提供完整 Agent 能力，其他后端在后续阶段按能力接入并明确降级。

产品的核心闭环是：

```text
理解项目与需求
  → 按需形成 Spec 和实施计划
  → 在隔离 Workspace 中执行
  → 代码、Diff、Plan 评论和运行时证据共同驱动修改
  → 人工/Agent 审查
  → 更新长期项目知识
  → 提交并交付 PR
```

### 1.2 产品原则

- **代码是中心，Agent 是协作者**：任何 Agent 操作都不能无故抢走代码窗口、破坏当前布局或覆盖用户未保存的修改。
- **证据优先**：完成工作必须有测试、运行输出、真实 UI、文件状态、diff 或其他可检查证据，不能只依赖 Agent 自我声明。
- **隔离与可审查**：并行工作优先使用独立 worktree；变更必须可定位、可评论、可回滚、可审查。
- **长期知识属于项目**：重要意图、决策、约束和术语不随 thread 消失。
- **原始历史不被改写**：fork、clone、merge、compact 等操作都保留源 thread 和来源关系。
- **能力按后端暴露**：Pi 的完整能力不被压缩成最低公分母；其他后端按实际接入能力开放功能，无替代方案的隐藏，有替代方案的明确标注降级差异。
- **不重复造已有能力**：Neovim 已有的编辑、文件树、终端、diff、搜索和窗口管理直接复用；已有 Pi extensions 直接安装使用。

### 1.3 目标用户

- 已经在 Neovim 中完成主要开发工作，希望使用 Pi 管理真实项目而不只是进行一次性问答的工程师。
- 需要并行执行多个 Agent 任务，同时保持代码审查能力的用户。
- 需要跨 thread 延续、分叉、汇总和审查长期工作的团队或个人。

典型使用流程见「核心端到端工作流」，本章不重复展开。

### 1.4 交付阶段

| 阶段 | 目标 | 主要范围 |
| --- | --- | --- |
| **阶段一：核心协同闭环** | 验证 Thread、Comments 与隔离工作区能否形成顺畅开发闭环 | Pi；Default 与 Managed Workspace；双 Buffer Thread、流式响应、Stop、Follow-up 与恢复；普通文件及 uncommitted Diff Comments；右侧评论侧边栏；基础 Diff 与验证证据；当前节点 Fork；同一 Project 内的 Handoff Merge |
| **阶段二：并行执行与审查交付** | 支持可追踪的并行工作、计划、独立审查和基础交付 | Common-prefix 与混合来源 Merge；子代理与系统结果回传；完整 Workspace 生命周期；Shared Plans；独立 reviewer 与修复循环；基础 PR 创建 |
| **阶段三：长期知识与多后端生态** | 形成完整 Agentic IDE 与可持续项目知识体系 | ACP 能力接入；Spec Graph；Settled；完整 PR 生命周期；通用 Extension UI；完整 Skills 体系 |

各阶段都必须保证已有能力可恢复、可审查且不丢失用户工作。后续章节描述完整产品能力，不代表所有能力都在阶段一同时交付。

## 2. 产品概念

| 概念 | 定义 |
| --- | --- |
| Project | 一个 Git 仓库，或一个无仓库的临时工作容器。不同仓库属于不同 Project。 |
| Workspace | Project 下一个实际工作目录。可以是原项目、独立 git worktree、已有外部 worktree 或临时聊天目录；Workspace 不是 Project 或 Git worktree 的同义词。 |
| Thread | 一个独立的 Agent 会话及其持久化历史，对应 Pi 的 session。产品文档与 UI 统一使用 Thread。 |
| Thread Branch | 同一个 Thread 内部的一条历史路径，不是独立 Thread，也不同于 Git branch。 |
| Turn | 一次模型响应及其产生的工具调用和结果。 |
| Comment | 用户对代码文件、diff、plan doc、spec 或 artifact 留下的结构化行级评论。 |
| Comment Batch | 一组勾选待发的 draft comments，可发往当前、已有或新建 Thread。 |
| Plan | 当前 Thread 内嵌的步骤计划；每次规划结束另行生成 `.pide/plans/` 下可 Review 的 plan doc。 |
| Artifact | Agent 产生的 spec、设计、报告、验证证据、PR body 等持久文件。 |
| Spec | 描述产品目标、架构、模块边界、合同和长期决策的项目文档。 |
| Fork | 从已有 Thread 的某个历史节点创建关联的新 Thread，记录父子关系且源历史不变。 |
| Merge | 将同一 Project 内至少两个 Threads 的有效上下文通过公共前缀继承或 handoff 整理成一个新 Thread 的操作；不改写原始历史，也不合并或移动来源代码。 |

## 3. 功能范围总览

| 模块 | 主要能力 |
| --- | --- |
| Projects & Workspaces | Git worktree 隔离、外部工作区、临时聊天、并行任务、Settled 生命周期 |
| Agent Threads | 主区域双 Buffer 会话、多模型、流式消息、steer/follow-up/interrupt、队列撤回、恢复、compact |
| Code Comments | 代码、Diff 与 Plan 行级评论、勾选子集分批投递、重定位、右侧评论侧边栏摘要、按需展开全文、Resolved/Reopen |
| Thread Fork & Merge | 显式 Fork、拆分 skill 派生子 Thread、公共前缀与 handoff 合并 |
| Spec Graph | 创建、搜索、导航、验证和持续维护项目长期知识 |
| Shared Plans | Thread 内嵌共享计划、`.pide/plans/` 计划文档、步骤状态、验证摘要、分步提交 |
| Changes & Review | 双侧/单栏 Git diff、逐行评论、独立 reviewer、修复循环 |
| Subagents & Background | 关联子 Threads、并行 fan-out、后台命令状态记录与结果投递 |
| PR & Delivery | PR body、push/create/sync、checks、review、merge-ready |
| Skills & Extensions | 精简核心 skills，直接复用用户已有 Pi packages、extensions、MCP 与认证 |
| Workbench | Neovim 0.12+ 原生 TUI 窗口、代码/Diff/Plan/Thread/Comments 协同与远程透明运行 |

---

## 4. Projects 与 Workspaces

### 4.1 Project 类型

- **Git Project**：普通 Git 仓库。
- **Scratch Project**：没有仓库的临时讨论或草稿空间。
- **Remote Project**：通过远程 Neovim/SSH/Tailscale 打开的项目，体验与本地一致。

### 4.2 Workspace 类型

- **Default**：原项目目录，必须由用户显式选择，不作为并行 Agent 的默认隔离方式。
- **Managed**：pide 创建的独立 git worktree 和 branch，用于普通任务隔离。
- **External**：用户已有 worktree，pide 只接管展示和会话，不擅自移动、重命名或回收。
- **Scratch**：无 Git 的独立目录，用于问答、设计和临时文件，不提供 branch/review/PR 功能。

### 4.3 Workspace 操作

- 创建、重命名、切换、挂载、归档和恢复 Workspace。
- 创建时选择 base ref、显示名称和初始 prompt。
- 展示 branch、base、ahead/behind、未提交变更、PR、CI 和活跃任务状态。
- 支持 Agent 请求“在 side workspace 中执行”，由用户授权后创建并启动新 thread。
- 支持从 scratch chat 继续到正式 workspace：先形成 handoff summary，再创建新 thread，保留来源链接。
- 支持从已有 thread（包括 merge 产生的 thread）创建 Managed workspace：携带 handoff 摘要与来源链接、当前 plan/task-spec、相关 comments、未解决冲突、假设和完成条件；新 worktree 中创建执行 thread，原 thread 作为设计来源保持不变。
- 每个 workspace 有独立 artifacts、plans、comments 和 thread 列表。

### 4.4 Settled 生命周期

- PR 已合并或关闭、长期无活动的 Workspace 可进入 Settled。
- 新消息、文件变化、终端工作或用户操作会重新激活它。
- 用户可手动 park 或恢复。
- Default 和 External 不被自动回收。
- 归档前明确展示仍运行的 thread、子代理和后台命令，避免误删工作。

## 5. Agent Threads

### 5.1 多会话

- 每个 Workspace 可同时存在多个独立 threads。
- 每个 thread 可拥有独立模型、thinking level、工作目录、plan 和后台命令记录。
- 支持普通独立线程、Fork 线程、拆分 skill 派生的子代理线程和合并产生的 thread（统一使用同一 Thread 模型）。
- 支持活跃、等待输入、排队、后台工作、完成未读、失败、已中断等状态。

### 5.2 对话与运行控制

- 发送 prompt 并流式展示文本、thinking、工具调用和结果。
- 运行中提供：
  - **Steer**：当前 turn 的工具调用完成后插入指令（默认合并消费已排队的全部 Steer）；
  - **Follow-up**：排入后续队列，等当前自动工作结束后逐条继续执行；
  - **Interrupt**：停止当前工作并立即发送新指令；
  - **Stop**：停止当前工作；
  - **Clear queue / Remove / Edit queued item**：清空队列、删除单条，或将单条排队消息连同附件与引用撤回草稿编辑，并支持在 Steer 与 Follow-up 间改道。
- 用户主动执行 Stop 或手动 Compact 前，默认排空未消费的用户排队消息并回填至输入草稿，防止停止后意外继续执行或丢失输入。
- Thread 处于等待交互回答（如弹窗提问或确认）状态时，直接发送新的 Steer 或 Follow-up 会自动取消挂起的旧交互并继续推进。
- 支持图片、文件引用、buffer、selection、diagnostics、comment 和 git diff 上下文；在代码区选中内容时可通过 `<Space>as` / `<Space>aS` 免切窗快速提问（默认发往当前活跃 Thread，运行中默认 Follow-up，显式 `S` 才走 Steer），不抢走编辑器焦点。
- 支持 skill 和 prompt template 调用与补全。
- 支持手动 compact、自动 compact 状态、token/cost/context usage 展示。
- 支持切换模型与 thinking level，并明确当前 thread 实际使用的模型。

### 5.3 历史与恢复

- 浏览、搜索、重命名、恢复和删除 threads。
- 刷新 Neovim、隐藏面板或关闭窗口不终止后台 thread。
- 重开后重新读取持久历史，再接入实时事件，不能只依赖已看到的流式事件。
- 支持查看完整 transcript、工具输入输出和子代理 transcript。
- 支持 Thread Tree 浏览、标签、历史节点预览和从节点继续。

## 6. 代码、Diff 与 Plan Comments

这是 pide 的核心差异化能力。代码、Diff 和 Plan 使用同一套评论与处理流程，区别只在原文加载方式和定位元数据。

### 6.1 创建 Comment 与加载原文

用户可以在以下内容上创建行级或选区 comment：

- **代码文件**：用户按日常方式打开和阅读普通文件，在一行或连续行（visual selection）上留 comment。
- **Diff**：通过 `:PideReview` 将未提交 diff、指定 branch/commit diff 加载到 Neovim buffer（Base 侧评论定位时自动进入），在新旧两侧（`Base` / `Modified`）留 comment。
- **Plan**：每次规划结束后，必须将本次 plan doc 写入当前 Workspace 的 `.pide/plans/`；通过 `:PidePlanReview` 或 `<Space>ap` 选择并加载 plan doc 到主工作区 buffer，再按相同方式留 comment。
- 在主工作区打开的 Spec、task-spec、artifact 或 PR body 文本。

创建 comment 不修改源文件内容，不插入 `//`、`#` 等真实代码注释。

### 6.2 Comment 内容

每条 comment 以 `[C-<id>]` 贯穿全生命周期追踪，保存：

- 唯一 ID（`C-<id>`）；
- 追加式多轮对话消息列表 `messages`（`{ role: "user" | "agent", text, turn_ref?, ts }`）：新建 `draft` 阶段的首条 `user` 消息可直接编辑；一旦发送，所有已发送的 `user` 与 `agent` 消息均**不可修改**；
- 可选未发送追问草稿 `pending_user_message`（对未 Resolved 的已发送评论追加新 `user` message 时暂存，待批量投递后锁定并追加进 `messages`）；
- 来源类型：`file`、`diff` 或 `plan`（Spec、artifact 等其他文本文档按 `file` 处理）；
- 文件路径及所在 workspace；Plan 必须记录 `.pide/plans/` 下的文档路径；
- diff side（`base` / `modified`）与固定 `base_ref`，仅 Diff 评论需要；
- 创建时的行范围、原文片段及必要上下文；
- 片段内容 hash 和可重新定位的 text quote；Plan 评论另保存整篇 plan doc 的内容 hash（`doc_hash`）；
- 当前状态：`draft`、`sent`、`dismissed`；发送后另向用户展示排队、处理中、待确认和 Resolved 等处理进度；
- `待确认` 表示 Agent 已按 `[C-<id>]` 关联回复并追加为 `agent` message、等待用户核对，不等于问题已解决；用户确认后标记 `Resolved`，折叠但保留评论与锚点，可再次展开查看，**且在后续 Thread 问答与批量投递中不再发送**；
- Resolved 评论支持 `Reopen`，恢复为待确认后才允许继续追加 `user` message，且保留原始对话与 Thread 历史；`dismissed` 仅表示用户主动清理评论与锚点，不代替 Resolved；
- 独立 reviewer 产出的 finding 直接以 `sent` + `待确认` 落成评论（首条 `messages[1]` 为 `role = "agent"`、来源标注 `reviewer`、无初始追问草稿，不新增评论状态）；用户可追加追问并发送，撤回未消费追问时保留原始 finding 正文；
- 锚点状态：`anchored`、`moved`、`outdated`；
- 发送目标 thread、发送时间与最新回复摘要；
- 关联的 Thread / Turn 消息引用（Thread 为完整执行上下文与工具过程的事实来源，单条 Comment 的 `messages` 以 `[C-<id>]` 归档属于该评论的多轮「评论—回复」对话）。

代码、Diff 和 Plan 评论共用上述草稿、投递、重定位、回复、Resolved/Reopen 和清理规则。类型专属字段可为空，但不能以另一种来源的字段替代：Diff 必须保存 side 与 `base_ref`，Plan 必须保存文档路径与整篇文档内容 hash（`doc_hash`）。

### 6.3 草稿与分批投递管理

- 在普通文件、Diff 或 Plan buffer 中按 `<Space>ac` 打开锚定在所评论行附近的浮窗：当前行无评论时新建 `draft` 评论；已有未发送草稿（新建 `draft` 或未发送的追问草稿）时直接载入编辑草稿；已有已发送且未 `Resolved` 的评论时打开多轮对话浮窗并可追加新的 `user` message；已 `Resolved` 的评论需先 `R` Reopen 才可继续追问。不提供单条评论的“发给当前 Thread”或常驻“编辑”按钮，也不区分单行/多行两种编辑器。
- 默认创建为 `draft`，不立即打断 Agent；原文行保留下划线与行号标记。主工作区默认只显示评论锚点，**不使用 virt_lines 或字符画边框展示评论正文**；确认定位后，在评论行附近以浮窗展示完整多轮对话，长文本在浮窗内部换行；Resolved 评论折叠保留。
- 右侧评论侧边栏在所有屏幕尺寸下都是唯一评论列表。每条列表项显示行号、截断的原文引用、最新评论/回复摘要和状态，不展示 Comment ID；截断仅用于列表展示，完整多轮消息、原文快照和发送上下文必须保留。评论行内不放置“定位”“查看 Thread”等按钮，动作全部由 buffer-local 键承担。
- 在评论侧边栏中移动选择只移动列表高亮（整条多行高亮），不自动切换原文。按 `Enter` 确认后才跳转：原文已打开时复用对应窗口，未打开时在主工作区打开原文并跳转；Diff 评论同时定位到正确的新旧侧，Plan 评论定位到对应文档与段落。跳转不得覆盖用户未保存的修改。定位后在评论行附近以浮窗以「用户评论 / Agent 回复」的多轮对话形式展示完整历史，浮窗内 `e` 编辑未发草稿或追加新的 `user` message、`Esc` 关闭。
- 评论全文的查看与草稿/追问编辑统一使用锚定在评论行附近的浮窗（同一机制、同一边框样式），浮窗底部可含一行简短按键提示（如 `e 编辑/追问 · Esc 关闭`）；切换 buffer 页签时浮窗自动关闭。**已发送的 `user` 与 `agent` 消息均不可修改**：新建未发草稿和尚未发送的追问草稿可直接编辑；对已发送且未 `Resolved` 的评论继续讨论时，通过在浮窗内往后追加新的 `user` message 存为待发追问草稿（自动勾选），再经右侧评论侧边栏 `s`/`S` 统一批量投递，绝不改写已发送历史。
- 支持跨文件、跨 Diff、跨 Plan 暂存草稿与追问草稿，并支持**勾选任意子集分批投递**：例如先勾选一批草稿发往已有 Thread A，再勾选另一批发往已有 Thread B，剩余草稿发往新建独立 Thread；也可把多条未解决评论的新追问合并成同一批次再次发往原所属 Thread。**更早标记 `Resolved` 或 `dismissed` 的评论在后续批量投递与 Thread 问答中不再发送。**
- 默认发送目标是当前活跃 Thread，可显式切换为其他已有 Thread 或新建独立 Thread；向非活跃 Thread 投递评论不会自动切换当前活跃 Thread，也不会抢走代码区焦点。
- 评论列表头部清晰展示当前发送目标与已勾选条数，未勾选待发项（`N = 0`）时禁止发送。
- 发送意味着立即把真实 prompt 交给目标 Thread 或其专属队列，不是填入输入框等待。目标 Thread 空闲时立即执行；运行中默认进入该目标自己的 Follow-up 队列，仅显式触发（`S`）才进入 Steer。
- 已发送评论的撤回入口统一位于目标 Thread / Queue（按 `r`），不在代码行内重复提供。只有显式撤回尚未消费的排队项（或执行 Stop / Compact / Interrupt 排空）时，才统一回滚文字与引用：首次发送的新评论退回 `draft`，已发送评论的新追问仅退回为待发追问草稿（保留此前已发送的 `messages` 历史）；系统队列 `queue.system` 独立保留。

### 6.4 发送上下文

发送内容按 `[C-<id>]` 块组织，至少包括：

- 本轮待发送的用户评论或新追加的 `user` message；
- comment ID（`[C-<id>]`）与来源类型；
- 相对文件路径；Plan 使用 `.pide/plans/` 下的相对路径；
- 最新重定位后的当前行范围；
- 代码片段、Plan 段落及必要上下文；
- diff side 和 base ref（如适用）；
- `anchored/moved/outdated` 状态；
- 用户要求的处理目标，并明确要求 Agent 按 `[C-<id>]` 分段回复以便逐条回写。

向原所属 Thread 发送后续追问时，仅附带 `[C-<id>]`、最新定位与本轮新追加的 `user` message，不重复灌入原 Thread 已有历史；已 `Resolved` 评论绝不再随后续问答发送。默认不附带整个 diff，Agent 可使用自己的文件、Git 和搜索工具继续调查。

### 6.5 重新定位与过期

- 评论身份由 ID、创建时快照、内容 hash 和 text quote 保持；行号是可更新的位置，不是评论身份本身。
- 文件未变化时保持 `anchored`。
- 代码文件或 Plan doc 变化后，结合 `vim.text.diff` 与唯一文本匹配重新定位：如果原文可唯一定位，更新行号并标记 `moved`。
- 原文不存在、匹配不唯一或文件删除时标记 `outdated`，仍保留创建时快照供核对。
- base diff 使用固定 commit，不随后续代码移动。
- 发送前重新计算定位，避免把错误行号发给 Agent；三类来源使用相同的快照、hash 和 text quote 机制。

### 6.6 处理与后续沟通闭环

- Agent Turn 完成后，系统根据 `[C-<id>]` 从回复中拆解出针对每条评论的回复内容，**append 保存为该评论的 `agent` message**（附对应 Thread/Turn 引用）；若 Agent 回复未按 `[C-<id>]` 标签分段，则兜底用该 Turn 的简短摘要与 Thread 链接 append 为本批次每条评论的 `agent` message。回复到达后评论进入 `待确认`，最新回复摘要同步展示在右侧评论侧边栏，批次回复不能自动把其中每条评论都视为已解决。
- 用户在评论侧边栏按 `Enter` 定位原文后，浮窗以多轮「用户评论 / Agent 回复」对话形式展示该 `[C-<id>]` 的完整往来记录。核对满意后可按 `r` 标记为 `Resolved`（折叠保留，且后续 Thread 问答不再发送）；仍需继续讨论时，可直接在浮窗按 `e` 往后追加新的 `user` message（存为待发追问草稿并自动勾选，经 Dock `s`/`S` 再次投递后由 Agent 继续按 `[C-<id>]` append 新的 `agent` message，形成单条评论的多轮对话），也可按 `t` 打开所属 Thread 主视图。
- 已 `Resolved` 的评论可展开查看历史对话，需先按 `R`（`Reopen`）恢复为 `待确认` 后才允许继续追加 `user` message；Reopen 不改写原始对话与 Thread 历史。
- 在评论列表按 `t` 可打开该评论所属的 Thread（查看 Thread 属于评论上下文操作，在侧边栏内以本地键完成，不占 `<leader>a` 前缀）；按 `d` 执行 `dismissed`，主动清理评论与锚点，不影响目标 Thread 的持久聊天记录。

## 7. Changes 与 Review

### 7.1 Diff 浏览

- 支持 uncommitted、branch、commit、merge-base 和指定 ref diff。
- 展示文件状态、增删行、旧新两侧和具体 hunk。
- 与 Neovim diff 模式、quickfix 和文件跳转配合。
- 文件在外部或 Agent 修改后及时刷新，不覆盖用户未保存的 buffer。

### 7.2 Review 方式

- 用户在代码、双侧 Diff 或 Plan doc 上逐行留草稿评论，按「代码、Diff 与 Plan Comments」统一流程勾选不同子集分批投递给目标 Thread 或新建 Thread；也可通过 Fork / 拆分 skill 派生子 Thread 并行排查，完成后汇总结论。
- Review 复用右侧评论侧边栏、评论行附近的多轮对话浮窗和所属 Thread：侧边栏展示摘要，按 `Enter` 确认跳转后以「用户评论 / Agent 回复」多轮对话浮窗展示完整记录；Agent 按 `[C-<id>]` 回复后进入待确认，用户可 `r` 标记 Resolved（后续问答不再发送），或 `e` 追加新的 `user` message 再次批量投递，也可 `R` Reopen 或按 `t` 打开所属 Thread，不单独拆出与 Thread 脱节的审查页。
- 支持独立 reviewer 子代理从两条轴进行冷审查：
  - **Standards**：仓库规范、架构和代码质量；
  - **Spec**：是否满足原始要求、是否遗漏或扩大范围。
- 只有能由代码、运行或明确规范支持的 finding 才进入正式问题列表。

### 7.3 修复循环

- review findings 与计划步骤返工请求可发送到新子 Thread，或以 Follow-up 排队发回原实现 Thread（不以 Steer 打断正在执行的工具调用；消费前撤回或发送失败时统一回滚对应状态）。
- 排队项的撤回只在目标 Thread / Queue 进行（按 `r`），不在代码行内提供第二入口。
- 修复后重新检查相关 finding 和 blast radius；只审查新增修订，不要求每次重看全部历史变更。

## 8. Thread 分叉、子代理与合并

### 8.1 Pi 原生能力确认

Pi 的 session 是由稳定 `id/parentId` 构成的 append-only entry tree，具备：

- **Fork**：从选定的早期用户消息之前创建新 session；原始 session 不变。
- **Clone**：复制当前 active branch 的当前状态，形成独立 session。
- **Tree navigation**：在同一 session 内移动历史节点，离开旧分支时保留旧分支，也可以生成 branch summary（同文件切分支目前由 Pi SDK / TUI 提供，RPC 模式仅暴露读取会话树与 `fork`/`clone` 新建会话）。
- **BranchSummary**：进入另一分支时携带旧路径的摘要，而不是全部消息。

这些能力支持 pide 的“从当前或指定历史分叉子代理”需求。

Pi 没有一个通用的、直接把多个独立 session 原生合并为一个 session 的操作。因此，跨 Thread Merge 是 pide 自己的产品能力，不能宣传为 Pi 原生 merge。

### 8.2 创建子代理

用户可以从以下来源创建子代理：

- 当前 thread 的最新状态；
- 当前 thread 的指定历史节点；
- 另一个 thread 或其指定分支；
- 一条 comment，或一批 comments 合并为一个子代理任务；
- 一批 comments 的逐条 fan-out：为每条 comment 分别创建一个关联子 Thread，各自携带该评论的完整上下文与来源链接，可并行运行、独立停止和审查；
- 一个 plan item、review item 或工作区任务；
- 多个 thread 合并后的新上下文。

从一个 Thread 勾选多条 comments 时，必须能显式选择“合并为一个任务”或“每条 comment 新建一个子 Thread”；后者不是把整批评论投递到同一个 Thread，也不要求先人工逐条执行 Fork。

创建时可设置：

- 任务目标和完成条件；
- 前台或后台运行；
- 独立模型与 thinking level；
- 角色类型，如 scout、planner、worker、reviewer；
- 使用当前 workspace 或独立 worktree；
- 上下文传递方式：常规委托默认使用干净上下文与最小任务包（fresh context），仅在需沿用前置探索状态、未提交修改或分支对比时显式继承或压缩上下文；
- 可使用的 skills、extensions 和工具范围。

### 8.3 子代理运行

- 支持前台、并行 fan-out 和后台运行。
- 子代理有独立 transcript，可随时查看和恢复。
- 后台完成结果在父 Agent 的下一个合适步骤投递，避免打断工具调用；系统回传队列与用户手工排队队列隔离，不受用户 `Clear queue` 影响。
- 同一结果被拉取后，不再重复推送。
- 支持停止单个子代理或全部子代理。
- 子代理达到轮次或预算上限时，先通过内部 Steer 要求总结当前进展与剩余问题，再终止运行，避免直接硬中断丢失线索。
- 子代理完成后可继续派生后续任务（返工与下一项默认启动干净新子代理）；递归深度、并发上限及可用工具/skills 由宿主统一硬性限制，不在各 skill 正文中重复堆叠防递归提示词。
- 非交互子代理遵循统一的 worker 自治边界：对可逆选择自行决策并说明原因，不向用户弹窗阻塞，仅在触及不可逆高危操作时停下等待确认。
- 子代理写入同一 workspace 时，必须明确共享文件风险；需要并行修改时优先独立 worktree。

### 8.4 跨 Thread Merge

Merge 的语义是：**在同一 Project 内创建一个新的工作 Thread，并将至少两个来源 Threads 的有效上下文组织进去。源 Thread 历史不变，来源代码不被合并或移动。**

基本边界：

- Merge 至少需要两个来源 Threads；单个 Thread 的延续使用 Fork 或 Clone，不称为 Merge。
- 第一阶段及当前最终范围均不支持跨 Project Merge；所有来源和 target Workspace 必须属于同一 Project。跨 Project 的信息传递需要未来作为独立能力定义。
- 所有来源位于同一个 Workspace 时，跳过 Workspace 选择，直接在该 Workspace 创建合并 Thread。
- 来源来自同一 Project 的多个 Workspaces 时，必须选择现有 target Workspace，或当场新建 Managed Workspace。
- 执行 Merge 时可选择新 Thread 的 backend、模型和 thinking level；同一 Workspace 时只跳过 Workspace 选择，不跳过这些配置。
- 选择 target Workspace 只决定新 Thread 的工作目录和代码上下文。代码同步、cherry-pick、patch 或重新实施是后续独立操作，不属于 Merge 本身。

支持选择：

- 多个独立 threads；
- 同一 thread 的多个 Thread Branches；
- 指定历史节点之前的上下文；
- comments、plans、artifacts 和决策日志作为附加材料。

Merge 方式：

Common-prefix Merge 相比无公共前缀的 Handoff Merge，可以复用真实共享祖先，避免重复继承相同消息，减少 token 消耗和多轮摘要造成的信息损耗；比较范围只需覆盖分叉后的后缀，因此更容易识别方案差异、结论冲突及其来源，同时保留可回溯谱系。它不自动判断哪个结论正确，也不合并代码。

1. **Common-prefix Merge（有真实公共祖先时优先）**：对于通过显式 Fork 或拆分 skill 派生、共享真实谱系的 Threads，主谱系组（primary lineage）优先从共同祖先离线截断物理 fork 一次（无法物理 fork 时退回空白 session + 结构化引用公共前缀，一个新 session 最多物理 fork 自一个谱系组），其余共享谱系组以结构化引用并入；公共前缀只继承或引用一次，仅比较和合并分叉点之后的后缀结论、证据与冲突。
2. **Handoff Merge（无公共祖先时默认）**：对于完全独立的 Threads 或跨后端无谱系会话，生成结构化合并摘要，包括共同目标、各来源结论、决策、证据、未解决项、冲突和 artifacts 链接，绝不伪造共享历史前缀。
3. **混合来源**：允许同时选择有共同祖先的 Threads 和完全独立的 Threads。相关来源保留公共前缀关系，独立来源通过 Handoff 加入；不能因混入独立来源而丢弃已有的公共前缀关系。
4. **Selected Context / Comparison First**：支持先对比各来源差异与冲突，或按需挑选关键条目组织进新 Thread。

Merge 不采用简单时间顺序拼接全部消息，因为这样会重复上下文、混淆角色并丢失真正的决策关系。

新 thread 必须记录：

- 所有来源 thread / Thread Branch 链接；
- 使用的合并策略；
- 纳入与排除的内容；
- 未解决冲突和假设；
- 可回到原始证据的路径；
- target Workspace 及新 Thread 的 backend、模型和 thinking level。

Merge 后仍可对任意来源再次 fork，形成可追踪的工作图。

## 9. 后台命令与子代理归属

### 9.1 后台命令

支持 `start`、`list`、`output`、`stop`，用于：

- dev server；
- 测试 watcher；
- 长构建；
- 日志采集；
- 其他需要持续运行但不应阻塞 Agent turn 的命令。

要求：

- 命令归属明确 thread 和 workspace；
- 保留有界日志和退出状态；
- 停止精确目标任务，不按进程名误杀；
- 页面关闭不终止任务，宿主退出时提供明确清理策略；
- 结果可在后续步骤反馈给 Agent。

### 9.2 子代理与后台资源的呈现归属

不单独设置常驻的“任务（Resources）”侧栏页签，按真实对象语义归位：

- **子代理（Subagents）即关联子 Threads**：由显式 Fork 或拆分 skill 创建的子代理本身就是带 `parent_id` 的 Thread，直接在主区域 Thread 选择器、左导航 Threads 和谱系树中查看与切换，拥有完整 transcript。
- **后台命令与服务记录在发起 Thread 中**：后台命令不是聊天会话，其启动原因、运行状态、退出码和有界日志链接直接记录在发起 Thread 的消息流、`queue.system` 回传通知或底部 Shelf 的 Background 页中，支持随时查看输出和精确停止，不强行伪装成 chat session。

## 10. PR 与交付

### 10.1 PR 创建

- 检查待交付变更已提交且工作区状态明确。
- 获取最新 base 并处理同步或冲突。
- 清理临时文件，审查完整 diff。
- 验证最终 tree，不机械重复已经有效的检查。
- 根据仓库 PR 模板、共享 plan 和真实证据生成 PR body。
- 支持 push、create draft/ready PR，以及 compare URL fallback。

### 10.2 PR 内容

- Summary 说明用户目标和变化原因。
- Changes 说明跨步骤变化、迁移、依赖和重要取舍。
- Testing 列出真实命令、结果和 before/after 证据。
- Merge Danger 标明可逆性、blast radius 和注意事项。
- UI 变化提供截图或录屏。

### 10.3 PR 生命周期

- 查看 checks、merge state、draft 和 review decision。
- 支持同步 base、更新 title/body、添加截图、处理 review comments。
- 支持调查 CI 失败、再次验证和修复。
- 支持 mark ready、merge、reopen 和删除远程分支，均需适当授权。
- 默认只读取一次状态；只有用户要求等待远端完成时才持续 watch。
- “CI green”不自动等于“可以 merge”，仍需独立检查完整变更和分支状态。

## 11. Skills 体系

### 11.1 设计原则

- 只保留少量核心 skills，避免把每个按钮或每种说法都做成 skill。
- Router、主要 workflow、共享 concept/reference 分离。
- 多数能力首先由产品 UI 和 Pi tools 提供，不通过新增 skill 重复实现。
- 同一概念只有一个权威定义，其他 skills 引用它。
- 支持加载用户已有 Pi skills，以及 Claude、Codex、Copilot、Gemini 等兼容 Agent Skills。
- 支持按项目启停、搜索、手动 `/skill:name` 调用和重新加载。

### 11.2 精简后的核心 Skills：12 个

| 核心 Skill | 用途 |
| --- | --- |
| `choosing-a-workflow` | 根据任务进入 onboarding、设计、调试、执行、审查、交付或直接回答，避免所有请求都走重流程。 |
| `onboarding-a-project` | 空项目形成目标文档，已有代码生成 Spec 图谱，已有 Spec 则审查和补齐。 |
| `designing-a-change` | 通过多轮访谈明确产品和技术决策，必要时用原型比较方案，并写入 task-spec、Glossary 或 ADR。 |
| `diagnosing-bugs` | 建立可复现反馈回路，最小化、假设、instrument、修复和回归验证；覆盖性能和 trace 分支。 |
| `executing-with-todos` | 将工作拆成可验证任务图，维护共享计划、证据和分步提交。 |
| `verifying-behavior` | 建立并维护项目验证路径，检查真实行为、性能数字和必要的形式化属性。 |
| `reviewing-changes` | 从 Standards 与 Spec 两轴审查，支持逐行评论、对抗审查和修复复审。 |
| `shipping-a-pr` | 完成最终验证、生成 PR、同步、处理 CI/review 并交付。 |
| `researching-and-explaining` | 基于代码、历史、文档和 primary sources 调研，并形成引用明确的解释或 handoff。 |
| `coordinating-agents` | 管理子代理、并行切片、方案竞赛、后台结果和长期任务决策日志。 |
| `maintaining-project-knowledge` | 维护 Spec 图谱、统一术语、ADR 和跨 compact 的关键上下文。 |
| `improving-agent-environment` | 将会话经验变成架构、类型、lint、CI、测试或更准确的 skill，而不是堆积提示词。 |

### 11.3 不单独新增的内容

以下能力作为上述 skills 的 sibling reference、产品功能或已有 extension 使用，不额外扩展 skill 数量：

- `ask_user_question`、visualize、web access；
- `managing-mcp-servers` 等 MCP 配置说明；
- PR body、comment package、decision log 等格式模板；
- `writing-for-agents`、`writing-workflow-skills`、`unslop/technical-writing` 等写作与工作流编写指南；
- TDD、Triage、Wayfinder、Software Factory、Formal Verification 的细分 playbook；
- UI 操作，如创建 comment、合并 thread、切换窗口。

## 12. Shared Plans 与分步执行

### 12.1 共享 TODO

- 每个 thread 有独立 plan，用户和 Agent 都可编辑。
- Group 表示一个用户目标，Item 表示可验证步骤。
- 简单的一到两步工作不强制创建计划。
- 同一时刻只有一个 `in_progress`。
- 支持 loose items，Agent 开始处理时再 promote 为正式任务。
- 支持 blocking edges，可并行处理所有无阻塞步骤，而不只支持线性列表。
- 用户可以重排、取消、添加和重新打开步骤。
- 自动推进未阻塞步骤（Nudge）时按 thread 状态分流：空闲时直接发送，运行中排入 Follow-up，处于等待用户输入状态时不催促。

### 12.2 步骤执行记录

每个步骤可记录：

- 状态和负责人；
- 工作说明与完成条件；
- 实现摘要；
- 验证命令和结果；
- commit subject；
- 相关 files、specs、changes 和 commits；
- review 状态与反馈。

### 12.3 分步提交

- 步骤开始时记录 Git baseline。
- 步骤完成时计算该步骤的真实 delta。
- 仅在能证明文件归属、没有外部 WIP 混入且工作区未被其他任务共享时自动提交。
- 不满足条件时保留未提交 change，不盲目执行 `git add -A`。
- 重新打开步骤后产生新的修订记录，不改写旧审查历史。
- 计划完成后形成可直接用于 PR 的 Summary、Changes 和 Testing。

## 13. Spec Graph 与长期项目知识

### 13.1 Spec 类型

- `goal-and-requirements`：产品目标、问题、用户、能力和 non-goals。
- `architecture-design`：系统拓扑、跨模块决策和 invariants。
- `module-design` / `submodule-design`：模块职责、边界和合同。
- `task-spec`：一项工作的临时设计，完成后标记 done 并保留为 artifact。

### 13.2 Spec 操作

- 搜索相关 spec 和具体段落。
- 查看 parent、depends-on、references、implements 关系。
- 创建、编辑、删除和验证 specs。
- 检查重复 ID、断链和 parent cycle。
- 支持从已有代码和文档初始化完整 spec graph。
- 支持将现有 ADR、架构文档和模块文档原地纳入，而不是制造重复副本。

### 13.3 统一语言与决策

- `GLOSSARY.md`（或单上下文仓库 `AGENTS.md` 的 Glossary 章节）维护项目统一术语，不包含实现细节。
- ADR 只记录难逆转、缺少背景会令人意外、存在真实 trade-off 的决策。
- 修改代码行为、模块边界或既有决策时，必须同时评估并更新相应 spec。
- 用户可以在 spec 上直接留 comment，并发送给 Agent 修正文档。

### 13.4 Skills 与 Compaction 后的知识连续性

- 只将与当前任务有关的 spec 和 skill 内容提供给 Agent。
- 大量 skills 采用搜索和按需加载，避免常驻上下文过大。
- compact 后恢复仍在指导当前工作的 skill/spec 摘要，必要时重新读取原文。

## 14. Neovim 0.12+ 界面与交互设计

> 完整可交互视觉与按键原型见 [`doc/ui.html`](./ui.html)。

### 14.1 设计目标与原生 TUI 边界

- **纯正 Neovim 0.12+ 原生 TUI**：所有界面完全由普通窗口、真实命名 buffer、单行 `winbar`（含 `%@` 可点击文本段）、`nvim_buf_set_extmark`（行号标记 + 下划线 + 行级高亮）和轻量 `minimal` 浮窗构成，**绝不假设存在 Web/HTML 按钮控件**。
- **Buffer 模型**：文件与 Thread Buffer 平级，tabline 为 buffer 页签（非原生 Tabpage）；只有 Workspace 使用原生 Tabpage（`:tcd` 绑定工作目录做隔离）。Thread Buffer 为 listed scratch buffer（`buftype=nofile`、`bufhidden=hide`、`swapfile=false`），切走不销毁、内容/草稿/光标状态保留。
- **统一字符网格**：等宽字体、统一行高；无圆角、阴影、hover 等 Web 质感；原生块状光标与 cursorline；无浏览器滚动条。
- **键位边界绝对干净**：在可编辑代码、Diff 与 Plan buffer 中，pide 仅注册 `<leader>a…`（如 `<Space>ac`、`<Space>aa`）前缀键，绝不覆盖 `c/C`、`r`、`gd`、`gt`、`gq` 等原生 Vim 操作符，也不篡改原生窗口跳转 `<C-w>h/j/k/l`；单字符短键（`j/k`、`Space`、`s`、`t`、`d`、`q`）仅在 pide 只读插件 buffer 与浮窗内局部生效。
- **主区域承载重阅读，侧栏保持单一轻量**：长对话、代码块、Plan 与多行输入放在宽敞的主区域 Thread 视图；右侧评论侧边栏只承载“评论列表”，不把聊天和任务塞进狭窄侧边栏。
- **隐藏面板不杀进程**：收起侧栏或切回代码只隐藏窗口，不终止后台 Thread、子代理或后台命令。

### 14.2 核心工作布局

**模式 A：日常代码阅读与行级评论（默认）**

```text
┌──────────────────────────────────────────────────────────────────┐
│ Tabline: jwt.lua │ notes.md │ pide://thread/t1        feat/auth │
├───────────────┬──────────────────────────────┬───────────────────┤
│ 可选左导航     │ 主工作区：代码 / Diff / Plan │ 右侧：评论列表     │
│ Threads       │  7  local token = ...        │ 发送到: 鉴权Thread │
│  鉴权 · feat/au│     （行内仅锚点）            │ 已勾选 2 条  发送  │
│   · Running   │ 12  if claims.exp < ...      │ [x] 草稿 Mod:L7   │
│  重试 · fix/re │                              │   ↳ 回复: ...     │
├───────────────┴──────────────────────────────┴───────────────────┤
│ 可选底部 Shelf：Queue ⇄ Background 双页（不承载评论列表）          │
└──────────────────────────────────────────────────────────────────┘
```

**模式 B：Thread Buffer 页签（按 `<Space>aa` 在 tabline 打开，切页签即返回）**

```text
┌──────────────────────────────────────────────────────────────────┐
│ pide://thread/t1 │ #1 鉴权 Thread  #2 副 Thread │ 评论(3) · ⋯   │
│  1 ## Plan（只读 Markdown transcript，行号 + cursorline）         │
│  2 - [x] 1. 提取 Bearer 令牌格式校验                              │
│  3 ### 你 / ### Agent（j/k 移动、v Visual、Esc）                  │
├──────────────────────────────────────────────────────────────────┤
│ pide://composer/t1 · claude-sonnet-4      r 撤回 · Stop · ^Enter │
│ 1 多行可编辑输入 buffer（行号 gutter，Enter 换行）                │
└──────────────────────────────────────────────────────────────────┘
```

### 14.3 各区域职责

#### 主区域：平级 buffer 页签与双 Buffer Thread

- 文件、Diff、Plan、Thread、Thread Tree、Merge 都是平级 buffer 页签；通过 `:PideReview` 加载 Diff（Base 侧评论定位时自动进入），通过 `<Space>ap` / `:PidePlanReview` 加载 plan doc；`<Space>ac` 留评论。
- 按 `<Space>aa` 打开当前活跃 Thread Buffer（尚无 Thread 时自动新建；已打开过则切到其既有页签）：
  - **上方会话窗（`pide://thread/<id>`）**：只读 Markdown buffer，复用原生 Treesitter 高亮与折叠，内嵌可选 `## Plan`、消息流与文件行号引用；具备与普通文件 buffer 一致的行号、cursorline、块状光标及 `j/k` 移动、`v` Visual、Esc；winbar 的 `#1/#2` 或 `Tab` 切换不同 Thread（同一窗口换 buffer），右侧仅保留 `评论(n)` 与 `⋯` 菜单（新建/Fork/拆分/Merge），不设“返回代码”段。
  - **下方输入窗（`pide://composer/<id>`）**：固定高度普通可编辑 buffer，行号 gutter 随草稿行数，天然支持多行粘贴、编辑与补全；winbar 显示当前模型、未消费队列摘要及 `r` 撤回、`Stop`、发送模式（`^Enter` 发送，发送键可配置；Ctrl+Enter 依赖终端增强键盘协议，不支持时用其他键位或 Ex 命令兜底）。
- 切换页签只换窗口显示的 buffer，不重写内容；原文件与 Thread 的内容、草稿、光标位置原样保留。

#### 右侧评论列表（Comments Sidebar）

- 右侧评论侧边栏**仅承载评论列表**（不包含 Thread 页和任务页），在宽屏和窄屏下都可切换显示（`<Space>ar`）。
- 列表项显示行号、截断的原文引用、最新评论/回复摘要和必要状态（含待发追问标记），不展示 Comment ID；完整多轮对话在确认跳转后查看。行内不放置“定位”“查看 Thread”等按钮，动作全部由本地键承担。
- 顶部清晰展示发送目标（`T` 切换）与 `已勾选 N 条待发 / 发送勾选评论 (s)`，未勾选时禁止发送；已 `Resolved` 评论不可勾选发送。
- 键盘闭环：`j/k` 只移动列表高亮（整条多行高亮，extmark 行级高亮实现），`Space` 勾选待发草稿或追问，`e` 编辑未发草稿或追加追问，`T` 选择发送目标，`s/S` 批量发送（Follow-up / Steer），`Enter` 确认并跳转到原文弹多轮对话浮窗，`t` 查看所属 Thread，`r/R` Resolved / Reopen，`d` 清理，`q` 收起评论侧边栏并归还焦点。
- 按 `Enter` 后，已打开的原文复用对应窗口，未打开的原文在主工作区打开（不覆盖带有 `[+]` 未保存修改的窗口）；随后定位到对应行或选区，并在评论行附近以浮窗展示完整多轮「用户 / Agent」对话。移动评论侧边栏选择不自动切换原文。

#### 评论浮窗（查看与追问编辑统一）

- 定位评论后，在评论行附近以浮窗展示原文快照与按 `[C-<id>]` 追踪的完整多轮「用户评论 / Agent 回复」对话（含尚未发送的追问草稿）；浮窗内 `e` 编辑未发草稿或向未 Resolved 评论追加新 `user` message、`Esc` 关闭。
- 查看与编辑使用同一浮窗机制与同一边框样式（`style = "minimal"` + border），长文本在浮窗内部换行；不使用 virt_lines 或字符画边框承载评论内容。
- 草稿/追问编辑统一为多行 scratch 浮窗（不区分单行/多行两种），已发送的历史消息只读展示、不可修改；`^Enter` 保存为草稿/追问草稿（自动勾选待 Dock 批量投递）、`Esc` 放弃；浮窗底部可含一行简短按键提示（快捷键 + 一两个词）。
- 切换 buffer 页签时评论浮窗自动关闭。

#### 左侧导航栏与底部 Shelf

- **左导航（`<Space>al`）**：仅展示 Threads，每项包含 Thread 标题、所属 Workspace 和状态（Running / Idle / Unread 等），不显示“当前目标”；点击或 `Enter` 打开对应 Thread Buffer。
- **底部 Shelf（`<Space>aq`，`:PideBackground` 直达 Background 页）**：承载 Queue（`pide://queue/<tab>`）⇄ Background（`pide://background/<tab>`）双页，按 `<Tab>`（或 `1`/`2`）切页，buffer URI 与 winbar 随之变化。Queue 页展示当前 Thread 的 Steer / Follow-up 待消费项并支持 `r` 撤回回填草稿；Background 页展示当前 Workspace 后台命令的运行状态、退出码、启动原因、命令与日志路径，支持 `<CR>` 查看有界日志、`X` 精确停止；评论始终通过右侧评论侧边栏查看。

### 14.4 Review 布局

```text
┌───────────────────────┬───────────────────────┬──────────────────┐
│ Base (HEAD~1)         │ Modified (Worktree)   │ 评论列表          │
│ 可留旧侧评论与定位     │ 可留新侧评论与定位     │ 分批勾选投递 / t  │
└───────────────────────┴───────────────────────┴──────────────────┘
```

- 宽屏左中两栏使用 Neovim 0.12 原生 diff（默认含 `indent-heuristic` 与 `inline:char` 字符级高亮），右侧复用评论列表（严格最多三栏）。
- 窄屏仍使用可切换的右侧评论侧边栏。单栏 Diff 通过顶栏切换段选择 Base ⇄ Modified；从评论侧边栏确认评论后自动定位到正确一侧，侧边栏的开闭不影响评论数据与后台工作。
- 从评论侧边栏确认定位 Base 评论时自动切到 Base 侧对应行，确认 Modified 评论时切到 Modified 侧；仅移动列表选择不触发切换。
- Plan Review 使用主区域单栏 plan doc 加右侧评论侧边栏，行级锚点、分批投递和确认跳转行为与代码、Diff 一致。

### 14.5 Thread Tree 与 Merge 视图

- Thread Tree（`<Space>at`）使用主区域只读 buffer，展示 Pi 会话历史分支、节点摘要与当前节点，支持 `f` Fork、`s` 干净上下文派发子代理、`m` 进入合并、`q` 栈式返回。
- Merge（`<Space>am`）以 `pide://merge` scratch buffer 呈现三步视图：
  1. 勾选同一 Project 内至少两个来源 Threads；支持来自不同 Workspaces 的来源。
  2. 核对合并策略并配置新 Thread：同一 Workspace 来源自动沿用原 Workspace；跨 Workspace 来源选择现有 target Workspace 或新建 Managed Workspace；同时可选择 backend、模型和 thinking level。混合来源分别保留公共前缀与 Handoff 关系。
  3. 预览或修订合并摘要后创建新 Thread。界面明确提示“只合并 Thread 上下文，不合并或移动来源代码”。
- Merge 全程可通过键盘完成；摘要修订与返回路径保持清晰，源 Thread 历史不变；合并结果以新的 Thread Buffer 页签打开。

### 14.6 临时交互与窗口保护

- 评论相关浮窗（查看、编辑）锚定在所评论行附近；发送目标、模型等选择器浮窗居中。均使用 `style = "minimal"` 浮窗，关闭后精确归还焦点；浮窗底部一行简短按键提示（快捷键 + 一两个词）。
- `<Space>a` 前缀引导（which-key 式）不设置自动消失定时器：执行完整序列、序列不匹配或按 Esc 时才消失。
- 当前 `<leader>a` 键位共 11 项（`s/S` 合算为 10 项）：`c` 评论、`a` 打开Thread、`s/S` 发送/Steer、`r` 评论栏、`l` 左导航、`q` 底部 Shelf（Queue ⇄ Background）、`t` Thread Tree、`m` Merge、`M` 模型、`p` 打开 Plan doc。不提供 AI 提问回答、Workspace 选择器、Diff/新旧侧切换等 leader 入口（工作区切换由 tabline 页签完成，Diff 由 `:PideReview` 或 Base 评论定位进入）。
- 所有插件专用窗口（评论列表、底部 Shelf、左导航、Thread 上下双窗口）统一启用 Neovim 0.12 `winfixbuf = true`（配合 `winfixwidth` / `winfixheight`），防止 `:e`、`:bnext`、`:cnext` 误替换插件面板，同时严禁覆盖用户带有未保存修改 `[+]` 的编辑窗口。

## 15. 核心端到端工作流

### 15.1 Feature 开发与分步验证

```text
明确需求与设计（更新 Spec / 创建共享 Plan）
  → 在隔离 Managed worktree 中按步骤实现与验证
  → 代码区审查 Diff、留评论修正细节
  → 生成证据明确的 PR 并交付
```

### 15.2 代码、Diff 与 Plan 评论驱动修改

```text
代码：用户直接打开文件阅读
Diff：执行 :PideReview 加载（Base 侧评论定位时自动进入）
Plan：规划结束写入 .pide/plans/，按 Space ap 或执行 :PidePlanReview 加载
  → 在原文按 Space ac 于评论行附近的多行浮窗中新建/编辑评论草稿
  → 在右侧评论侧边栏查看截断摘要，勾选不同草稿批次发往目标 Thread（T 切换发送目标）
  → 各目标 Thread 独立执行或入队，Agent 回复按 [C-<id>] 拆解 append 为各评论的 agent message，评论进入待确认
  → 在评论侧边栏按 Enter 定位原文，在评论行附近的浮窗中以多轮「评论—回复」对话形式核对全文
  → 核对满意后按 r 标记 Resolved（折叠保留，后续 Thread 问答不再发送）；仍需继续时在浮窗按 e 追加新的 user message（存为待发追问草稿，s/S 再次批量投递并继续 append 新一轮回复），或按 t 打开所属 Thread
  → Resolved 评论需先 R Reopen 才可继续追问；按 d 才主动清理评论与锚点
```

### 15.3 分叉探索与多 Thread 合并

```text
当前 Thread 遇到复杂子任务或多方案取舍
  → 按 f 显式 Fork 或按 s 调用拆分 skill 创建关联子 Threads 并行推进
  → 对多条 comments 选择逐条 fan-out 时，为每条 comment 分别创建关联子 Thread
  → 按 m 选择同一 Project 内至少两个来源 Threads，支持混合谱系来源
  → 同一 Workspace 直接合并；跨 Workspace 选择现有 target 或新建 Managed Workspace，并配置新 Thread
  → 在合并产生的新 Thread 中继续实施；源历史不变，来源代码不由 Merge 移动或合并
```

## 16. 验收标准

### 16.1 核心闭环

- 用户可以不离开 Neovim，从已有代码库初始化 Spec，完成一个 feature，审查变更并创建 PR。
- 每一步都有可见状态、证据和可返回的原始材料。
- Agent 修改代码后，代码区和 diff 能正确刷新，且不丢失用户未保存修改。

### 16.2 Comments

- 能在普通文件和 Diff 新旧两侧通过 `<Space>ac` 直接新建或编辑行级草稿评论；`:PideReview` 能正确加载 Diff，Base 侧评论定位时自动进入并切到 Base 侧。
- 每次规划结束都在当前 Workspace 的 `.pide/plans/` 生成 plan doc；`:PidePlanReview` / `<Space>ap` 能加载文档，并通过相同 `<Space>ac` 流程留评论。
- 跨文件、跨 Diff、跨 Plan 暂存草稿后，可勾选不同子集分别批量投递给当前活跃 Thread、指定已有 Thread 或新建独立 Thread，且不改变当前活跃 Thread、不抢走原文焦点。
- Agent 收到的来源类型、文件路径、行号、片段和 comment 内容准确；Diff 的 side、`base_ref` 与 Plan 的 `.pide/plans/` 路径、内容 hash 均正确。
- 代码文件或 Plan doc 变化后，comment 能通过 `vim.text.diff` 与 quote/hash 重新定位，或明确标记 `outdated`；三类来源遵循相同定位规则。
- 右侧评论侧边栏在宽屏和窄屏下都是唯一评论列表，列表仅显示行号、截断原文引用和截断评论摘要，不显示 Comment ID；后台完整信息不因此被截断；行内无“定位”“查看 Thread”等按钮，`T` 切换发送目标、`t` 查看所属 Thread。
- 在评论侧边栏中移动选择不自动跳转；按 `Enter` 后复用已打开的原文窗口，或在主工作区打开原文（不覆盖 `[+]` 未保存窗口），再在评论行附近以浮窗展示完整多轮「用户 / Agent」对话，浮窗内 `e` 编辑未发草稿或追加新的 `user` message、`Esc` 关闭，切换 buffer 页签时浮窗自动关闭。Resolved 后折叠保留且后续问答不再发送，可 Reopen 后再追问；按 `d` 才主动清理。
- 新建草稿与未发送追问草稿可直接编辑；已发送的 `user`/`agent` 消息均不可修改。Agent 回复按 `[C-<id>]` 拆解并 append 为各评论的 `agent` message（未分段时以 Turn 简短摘要兜底），追加新 `user` message 再次批量投递后继续 append，形成以 `[C-<id>]` 全周期追踪的多轮对话。

### 16.3 Fork 与 Merge

- 能通过显式 Fork 或拆分 skill 从当前或指定历史节点创建关联子 Thread（记录 `parent_id` 与 `fork_entry_id`）。
- Fork / 拆分后原 Thread 不变，子 Thread 拥有独立 transcript 与队列。
- 从同一 Thread 勾选多条 comments 并选择逐条 fan-out 时，每条 comment 都创建一个独立子 Thread，携带各自完整上下文与来源链接，可独立停止和审查。
- Merge 至少选择同一 Project 内两个来源 Threads，不支持跨 Project Merge；单个 Thread 只提供 Fork 或 Clone。
- 同一 Workspace 来源直接在该 Workspace 创建合并 Thread；跨 Workspace 来源可选择现有 target Workspace 或新建 Managed Workspace，并配置 backend、模型和 thinking level。
- Merge 只组织 Thread 上下文，不合并或移动来源代码。混合来源中，相关 Threads 的公共前缀只继承一次，独立 Threads 通过 Handoff 加入，不伪造共享历史或改写源历史。

### 16.4 Workspaces 与 Plans

- 并行 Agent 默认在独立 worktree 中运行。
- 能从已有或合并 thread 创建 Managed worktree，并携带 handoff、plan/task-spec、相关 comments 和来源链接。
- 共享 plan 能反映步骤、阻塞、验证和提交状态；规划结束后的 plan doc 位于 `.pide/plans/` 且可打开 Review。
- 不安全的情况下不自动提交，不把其他任务或用户 WIP 混入 commit。

### 16.5 Extensions 与 Skills

- 能直接复用用户已安装的 Pi packages、skills 与通用交互协议。
- 核心 skill 数量保持精简，没有为重复说法或单个 UI 操作新增大量 skills。
- ACP backend 下不支持的能力明确降级，不影响基本聊天、comments 和 review。

### 16.6 UI（Neovim 0.12+ 原生 TUI）

- 界面全部使用 Neovim 0.12+ 原生 buffer、window、`winbar`、extmark（行号标记、下划线与行级高亮）与 `minimal` 浮窗实现，不依赖任何 HTML 按钮假设；专用窗口启用 `winfixbuf` 保护。
- 可编辑代码、Diff 与 Plan buffer 仅使用 `<leader>a…` 前缀键，不覆盖任何原生 Vim 操作符或窗口跳转键。
- `<Space>aa` 在 tabline 以独立 buffer 页签打开「上只读 Markdown transcript + 下可编辑 composer」的 Thread Buffer，与文件 buffer 平级切换、原内容不丢失；transcript 具备普通文件 buffer 的行号、cursorline、`j/k`/`v`/Esc 行为；右侧评论侧边栏仅承载“评论列表”，不设独立“任务”tab。
- 宽屏和窄屏都通过可切换的右侧评论侧边栏使用评论列表；底部 Shelf 用于 Queue ⇄ Background 双页（队列撤回与后台命令状态、退出码、有界日志及精确停止）。
- 评论全文的查看与编辑统一使用锚定在评论行附近的浮窗，不使用 virt_lines 或字符画边框；Resolved 折叠保留且可 Reopen，Dismissed 才清理锚点。Review、Plan Review、Thread、Thread Tree 和 Merge 均有明确键盘进入与返回路径。
- 左导航仅展示 Threads（标题 + 所属 Workspace + Running/Idle 等状态），不显示“当前目标”；`<leader>a` 前缀引导无自动消失定时器，执行完整序列、不匹配或 Esc 时才消失。
