# pide.nvim 项目综合评审报告

> **评审基线**：分支 `ljie-PI/phase3-plan`（`HEAD = 99acfe3`）  
> **覆盖范围**：`doc/prd.md`、`doc/ui.html`、阶段一/二全量代码与测试（114 个生产 Lua 文件 / 56,395 LOC；25 个测试 Lua + `mock_pi.py` / 31,308 LOC）、`doc/plans/phase3.md`  
> **交叉校验**：静态检查（`make check`）、全量 headless 单测、以及与已安装真实 Pi CLI（`@earendil-works/pi-coding-agent@1.10.0`）官方 RPC 协议文档（`rpc.md`、`rpc-commands.md`、`json.md`、`rpc-extension-ui.md`）的逐项比对。

---

## 0. 综合评估总览

### 总体结论

**pide.nvim 是一个产品定位极其清晰、架构纪律远超绝大多数 Neovim 插件、但当前面临“纸面/Mock 完备度高 vs 真实 Pi 终端实战闭环尚未跑通”这一核心张力的项目。**

项目最大的成功在于**产品内核立得住**（以代码为中心、统一 `[C-<id>]` 多轮代码/Diff/Plan 评论、Workspace 隔离代码 vs Thread Merge 仅整理上下文）且**架构守卫极硬**（手写 Lua Tokenizer 静态校验 9 个封闭域与无环 DAG，139 文件 `luacheck` 0 警告，Linux + Windows 双平台测试全绿）。

但深度代码走查与真实 Pi RPC 协议比对也暴露出几个**不能带入阶段三收尾的硬伤**：
1. **真实 Pi RPC 协议偏离被 `mock_pi.py` 掩盖**：未对接 `agent_settled` / `willRetry` / 自动压缩与重试事件；`compact`（5s）与 `run_ephemeral`（15s）同步阻塞主线程；阶段三 Extension UI 计划中的字段名与真实 Pi 协议不一致。
2. **主线程性能雷区**：`tabline.render()` 每次 Neovim 重绘都会**无缓存地同步起 4–5 个 `git` 子进程**。
3. **Day-0 上手与键盘闭环断点**：没有任何 Ex 命令或自动逻辑打开/新建 Workspace（只能手写 Lua）；进入 Thread Buffer 后因 `winfixbuf = true` 且未提供无鼠标返回代码的快捷键，形成真实键盘死胡同。
4. **阶段二已存在 3 个高价值功能 Bug**：Agent 触发的 `pide-plan-patch` 漏调 `run_plan_lifecycle_hooks`（导致自动 step commit 不触发）、Subagent 创建浮窗暴露底层必拒的 `fork/compact`、`ui/floats.lua` 句柄清理笔误。
5. **体量与复杂度膨胀**：仅阶段一/二生产代码已达 56.4k 行（10 个文件超过 1,000 行，`thread/init.lua` 门面高达 1,932 行），`merge/` 与 `step_commit` 投入占比偏重，单测串行耗时近 5 分钟。

### 四维评分卡

| 评审维度 | 综合评级 | 核心评价 |
| --- | :---: | --- |
| **1. 需求设计（`doc/prd.md`）** | **B+（8.2 / 10）** | 产品心智模型与差异化极强，阶段三做减法非常理性；但缺少 Day-0 Workspace 入口与全局状态总览，部分机制（分步自动提交、多谱系混合 Merge）复杂度与收益倒挂，若干边界（Steer 模式、自动 Compact、Subagent 角色/上下文）与实现脱节。 |
| **2. 交互设计（`doc/ui.html`）** | **B（7.6 / 10）** | Neovim 原生哲学拿捏极准（零 Vim 键污染、无 `virt_lines` 侵入、`winfixbuf` 保护）；但存在“进 Thread 无默认键回代码”的键盘陷阱、部分键位高频/低频倒挂、多面板同名键语义分裂，且 `ui.html` 原型本身已严重滞后于阶段二/三并存在多处坏链与自相矛盾。 |
| **3. 阶段一/二实现与架构** | **B（7.8 / 10）** | 分层 DAG 守卫、跨平台锁/进程管理、长 Transcript 性能优化均属上乘；但被 3 类问题拉分：真实 Pi RPC 协议偏离与同步阻塞、`tabline` 同步 git 风暴、以及 3 个可复现逻辑 Bug + 巨文件膨胀。 |
| **4. 阶段三计划（`doc/plans/phase3.md`）** | **B+（8.0 / 10）** | 范围克制、目标直击断层、模块拆分与安全边界清晰；但需立刻修正 P3-2 真实 Pi 协议字段错误、补入前置「真机对齐 + 性能/Bug 修复 + Day-0 入口」批次（P3-0），并解决 D2 键位倒挂与 D12 Settled 展示矛盾。 |

---

## 1. 需求设计评审（`./doc/prd.md`）

### 1.1 做得非常好的地方

1. **差异化价值锚点清晰**：没有做“把 Claude Code / Pi TUI 塞进 Neovim 终端分屏”的套壳，而是真正围绕 Neovim 工程师的日常高频闭环重新设计：
   - **代码是中心，Agent 是协作者**（§1.2）：严禁抢焦点、破布局、覆盖 `[+]` 未保存修改。
   - **代码 / Diff / Plan 统一 `[C-<id>]` 多轮评论模型**（§6）：不向源码插注释、已发消息不可变（append-only）、严格区分 `待确认` vs `Resolved`（折叠保留且不再重发）vs `dismissed`（主动清理），以及 `Reopen` 与队列撤回双路径回滚，状态机逻辑极其严密。
   - **Workspace 隔离代码 vs Thread Merge 仅整理上下文**（§2、§8.4）：提前切除了“隐式合并代码”这一灾难性歧义。
2. **概念模型与底层诚实度高**：§2 明确区分 `Project ≠ Workspace ≠ Git worktree`、`Thread ≠ Thread Branch ≠ Git branch`；§8.1 如实交代 Pi RPC 的真实边界（无原生跨 session merge、RPC 不支持同文件 tree 切分支），没有画大饼。
3. **阶段三战略裁剪果断**：把 ACP 多后端、Spec Graph、内置 12 Skills、无 Git Scratch Workspace 从当前基线移除，聚焦把 Pi 单后端闭环做透，是产品成熟度的体现。

### 1.2 不合理、缺失与存在矛盾的问题

1. **【P0】缺失 Day-0 启动与多 Workspace 全局视图需求**：
   - §4.3 要求“创建、重命名、切换、挂载、归档和恢复 Workspace，并展示 branch、base、ahead/behind、未提交变更、PR、CI 和活跃任务状态”，但 §12.6 又硬性规定**“不提供 Workspace 选择器……工作区切换由 tabline 页签完成”**。
   - 这导致两个直接断层：
     - **首次打开仓库**：用户用 `nvim` 打开项目后，Default Workspace 是自动打开还是手动触发？PRD 完全未定义。
     - **多工作区 / Settled / Archived 管理**：一旦并行开 3–5 个 Managed worktree 或把已完成的工作区 Park/Archive，仅靠 `gt/gT` 盲切 Tabpage 根本无法一览各工作区的 PR/CI/活跃任务状态，也看不到已隐藏的 Settled/Archived 工作区。
2. **【P1】两项高复杂度需求存在明显的 ROI 倒挂**：
   - **§11.3 分步自动提交（Step Auto-Commit）**：要求追踪 step baseline、归属全部写入文件、验证工作区独占性并在步骤完成时自动 commit（默认 `auto_commit = true`）。现实中 Pi Agent 大量依赖 `bash` 工具运行 formatter、代码生成器、测试更新 snapshot 或修改 lockfile，而 `bash` 的文件副作用无法可靠归属——fail-closed 意味着真实开发里绝大部分步骤都会被拒交，耗费 ~1,055 行精密代码却命中率很低。**建议**：将该能力降级为“基于 step 记录生成建议 commit message + 展示变更文件清单 + 用户一键确认提交”，或默认 `auto_commit = false`。
   - **§8.4 多谱系混合 Common-prefix 物理 Fork Merge**：为“主谱系组离线截断物理 fork 一次 + 次谱系组结构化引用 + 独立来源 Handoff + Comparison First + 三段式摘要”投入了 7,305 行代码（全项目第 4 大域，超过 `comments/` 与 `subagents/`）。在真实并行探索中，结构化 Handoff 摘要 + 来源链接已能覆盖绝大多数场景；多谱系截断物理 fork 心智复杂且容易让用户误解上下文状态。建议稳定现有实现后不再继续加复杂特性。
3. **【P1】PRD 内部与实际能力存在多处未对齐**：
   - **Steer 默认合并语义（§5.2）**：PRD 写明“默认合并消费已排队的全部 Steer”，但 Pi RPC 文档显示 `set_steering_mode` 默认为 `"one-at-a-time"`（受用户 Pi 配置影响），PRD 未声明 pide 是强制下发 `set_steering_mode("all")` 还是遵循 Pi 自身配置。
   - **自动 Compact / 自动 Retry 缺失状态规格（§5.2）**：提了一句“自动 compact 状态”，但未定义自动压缩、上下文溢出恢复、API 限流重试期间 Thread 的状态标签、用户输入队列行为与失败回退。
   - **Subagent 角色与上下文模式（§8.2）**：PRD 承诺角色包含 `scout、planner、worker、reviewer` 且支持继承/压缩上下文，但阶段二只实现了 `worker`/`reviewer` 与 `fresh` 模式，阶段三计划也未处理该落差——要么在 PRD 收窄承诺，要么在阶段三补齐。
   - **Remote Project（§4.1）边界模糊**：未区分“SSH 到远端跑 Neovim”与“本地 Neovim 远程挂载仓库”；当前架构仅支持前者，且依赖稳定 `hostname` 做单写者锁判定（容器/重启换 hostname 会误降级只读）。
   - **§10.1/§10.2 混杂“软工作流建议”与“硬软件需求”**：“清理临时文件”“不机械重复已经有效的检查”“UI 变化提供截图或录屏”无法由插件机械保证，建议拆分为「插件强制门禁」与「Prompt / 模板引导」。
4. **【P2】§14 验收标准缺失非功能指标**：缺少 UI 响应延迟预算（如 tabline 渲染耗时）、真实 Pi CLI 联调验收项与大仓库/大 Diff 降级阈值。

---

## 2. 交互设计评审（`./doc/ui.html`）

### 2.1 做得非常好的地方

1. **极度克制的 Neovim 原生 TUI 边界**：
   - 可编辑代码/Diff/Plan buffer 仅占 `<leader>a…` 一个前缀，不碰 `c/C/r/gd/gt/gT/gq/<C-w>`。
   - 坚决不用 `virt_lines` 塞评论正文，而是用 sign + 下划线 + 锚定 `minimal` 浮窗承载 `[C-<id>]` 多轮对话。
   - 坚持“侧栏移动不自动跳文件、`Enter` 才跳转且绝不覆盖 `[+]` 脏窗口”、“`<leader>a` 引导浮窗无超时”、“专用窗口统一 `winfixbuf = true`”、“宽屏三栏 / 窄屏 `<78` 列单栏 Diff 自适应”。
2. **空间分配合理**：宽敞主区读长对话和写多行 Prompt，窄侧栏只放单职责评论摘要列表，底部 Shelf 放队列与后台命令。
3. **原型载体选型得当**：用单文件 HTML 严格约束在 4:3 等宽字符网格内、去掉 HTML 按钮拟物感、并附带 6 大交互规格表（Atlas），作为早期交互共识工具非常有效。

### 2.2 核心交互痛点（真实使用会卡壳的地方）

1. **【P0】进入 Thread Buffer 后存在“纯键盘返回代码”死胡同**：
   - PRD §12.3 与 `doc/ui.html` 明确要求 Thread Buffer **不绑定 `q`**，“切页签即返回”。
   - 实际代码（`lua/pide/ui/views.lua:430-439`）为 transcript 和 composer 均设置了 `winfixbuf = true`；同时：
     - `<Tab>` / `<S-Tab>` 在 Thread 内绑定为“切换下一个/上一个 Thread”，而不是切换 tabline 页签；
     - 再按一次 `<leader>aa`（`ui/tabline.lua:433-485`）只会重新激活当前同一个 Thread 页签，不会切回代码；
     - 原生 `<C-^>`、`:b#`、`:bn`、`:e` 在 `winfixbuf = true` 窗口下全部触发 `E1513` 报错；
     - `:PideTabNext` / `:PideTabPrev` 没有绑定任何默认快捷键。
   - **结果**：不配自定义快捷键、不用鼠标的用户按 `<Space>aa` 进入 Thread 后，**只能手敲 `:PideTabPrev` 或 `:PideTab 1` 才能回到代码**。
   - **建议**：让 `<leader>aa` 在当前焦点已在 Thread/Composer 窗口时自动切回最近的文件/Diff 页签（toggle 语义），并在 Thread transcript 补充显式返回键（如 `<BS>` 或 `g[`/`g]` 切同工作区 peer tab）。
2. **【P1】双层 Tab 模型存在显著认知负担**：
   - 原生 Tabpage = Workspace（`gt/gT`），Workspace 内部 Tabline = 文件/Thread/Diff 平级页签（`:PideTabNext/Prev`）。Neovim 用户对 `gt/gT` 的肌肉记忆与“上方 tabline 显示文件页签”天然冲突——眼睛看着 tabline 里排着 `jwt.lua | pide://thread/t1`，下意识按 `gt`，结果切走了整个 Workspace。
   - 建议在 tabline 右侧或文档/引导里用更清晰的视觉层级区分“Workspace Tabpage `[1/2]`”与“当前工作区 Buffer 页签”，并提供一组可选/默认的 peer tab 切换方式。
3. **【P1】高频/低频按键人体工学倒挂与跨面板键位语义分裂**：
   - **倒挂**：Phase 3 把高频切换面板 Comment Dock（`r` → `R`）与 Left Nav（`l` → `L`）迁到需要按 Shift 的大写键，却把低频触发的 `:PideReviewRun` 放在小写 `r`。高频动作成本反而升高。
   - **语义分裂**：同一字母 `r/R` 在不同视图下含义完全不同：
     - 全局 `<leader>a`：`r` AI 审查 / `R` Comment Dock
     - Thread：`r` 撤回队首
     - Comment Dock：`r` Resolved / `R` Reopen
     - Thread Nav（P3）：`R` Rename
     - `:PideReview`（P3）：`R` AI 审查
     - `:PidePrStatus`（P3）：`r` Refresh / `R` Mark Ready
   - **单条评论发送链路偏长**：代码内 `<Space>ac` 写完一条草稿评论，若只想立刻发给当前 Thread，必须跳 Dock → 确认勾选 → `s`。虽然与 `<Space>as`（选区快问）分工不同，但两者心智边界需更清晰（`as` = 一次性快问，不落 `[C-id]`；`ac` = 可追踪/多轮审查评论）。
4. **【P2】底部 Shelf 高度局促**：`ui/shelf.lua:16` 固定 `SHELF_HEIGHT = 6`，标题加分隔线占去 2 行后仅剩 4 行可见列表，Queue + Background 多条任务时极易频繁滚屏（建议默认 8–10 行或按终端高度百分比动态夹紧）。

### 2.3 `doc/ui.html` 原型自身的维护失真问题

`doc/ui.html` 目前已**无法作为阶段二/三的单一事实交互规格**，存在多处直接矛盾与死代码：

| 问题类别 | 具体位置（`doc/ui.html`） | 与当前设计 / 实现的冲突 |
| --- | --- | --- |
| **Leader 键处理器缺失** | `renderLeaderGuide()` L2899–2905 vs `keydown` L3145–3159 | 引导弹窗展示了 `r AI审查`、`p Plan文档`，但 `keydown` 分支完全未实现 `r` 和 `p`，按键无响应。 |
| **旧键位文案残留** | L2131、L2317、L2648 | 仍提示“按 `Space a r` 打开右侧评论栏”，未同步为 `Space a R`。 |
| **Tabpage 模型冲突** | L2224 | 仍写“Workspace 与 Tabpage 解耦：默认原地切换工作区，仅显式按 t 时新建 Tabpage”，直接违背 PRD §12.1 和 `workspace/init.lua` 实现。 |
| **Thread 局部键冲突** | Atlas L446 & JS L3223 | 原型写 Thread 绑定 `a`/`1`/`2` 切评论栏、`m` Merge；实际 `lua/pide/ui/thread_actions.lua` 中 `a` 是**附加图片**、`P` 是 Plan、`X` 是停子代理、`.` 是菜单，并无 `1`/`2`/`m`。 |
| **阶段二/三核心 UI 全缺失** | 全文 | 缺少 Plan 视图、Subagent 创建/Fan-out 浮窗、AI Reviewer 启动与 Findings 闭环、Extension UI 4 类弹窗 + Widget/Status、PR Preview & PR Status 面板、Workspace Settled。 |
| **不可达死函数** | L2165–2200、L1960–1986 等 | `simulateAgentReplyComments`、`simulateAgentWrite`、`setTotalCols`、`toggleDirty`、`cycleThreadState` 已无任何 UI 按钮触发，无法演示窄屏 Diff、脏 buffer 保护和重定位。 |

**建议**：要么把 `doc/ui.html` 明确降级为“阶段一基础布局历史原型”并精简/归档，要么在阶段三落地时同步修掉矛盾并补齐 Extension UI / PR / Reviewer 规格表，避免团队被过时原型误导。

---

## 3. 前两个 Phase 的实现与架构评审

### 3.1 代码量分布与架构全景

当前仓库共 **114 个生产 Lua 文件（56,395 LOC）** + **25 个测试 Lua + `mock_pi.py`（31,308 LOC）**，`make check` 0 警告，21 个测试套件全部通过。

| 域（Rank） | 文件数 | 生产 LOC | 占比 | 最大单文件 | 简评 |
| --- | :---: | :---: | :---: | --- | --- |
| `thread/` (20) | 19 | 10,298 | 18.3% | `thread/init.lua` (1,932) | 职责过载最严重，`init.lua` 暴露 63 个 `M.*` 函数 |
| `ui/` (30) | 22 | 9,688 | 17.2% | `ui/subagent_create.lua` (1,826) | `panel`/`list`/`floats` 抽象良好，但表单浮窗过重 |
| `review/` (40) | 11 | 7,510 | 13.3% | `review/session.lua` (1,428) | 引擎扎实，但缺交互入口且 `session`/`fix_loop` 偏大 |
| `merge/` (40) | 12 | 7,305 | 13.0% | `merge/handoff.lua` (1,344) | 投入占比偏高，超过 `comments/` 与 `subagents/` |
| `comments/` (31) | 13 | 6,648 | 11.8% | `comments/subagent.lua` (1,280) | 核心差异化实现扎实，协议/重定位边界清晰 |
| `subagents/` (15) | 10 | 5,347 | 9.5% | `subagents/native.lua` (1,083) | 预算监管、并发限流、自治边界设计完整 |
| L0 + L4 | 11 | 3,680 | 6.5% | `process.lua` (961) | 跨平台进程与 L4 组合根结构干净 |
| `workspace/` (10) | 7 | 2,314 | 4.1% | `workspace/init.lua` (841) | 存储、锁、隔离精干；缺异步状态缓存与打开命令 |
| `pr/` (50) | 5 | 2,226 | 3.9% | `pr/body.lua` (587) | 门面清爽，runner 注入可测性极佳 |
| `background/` (12) | 4 | 1,379 | 2.4% | `background/supervisor.lua` (863) | 简洁聚焦，崩溃恢复与有界日志可靠 |

### 3.2 做得非常出色的工程亮点

1. **静态强制的封闭域 DAG 架构（`tests/arch_guard.lua`）**：
   - 自己实现 Lua 词法扫描器跳过注释与普通字符串，同时检测 `require(...)` 与 `v:lua.require` 回调，强制检查跨层无逆向依赖、域外禁穿内部模块、域内无环、内部禁引本域 `init.lua`，甚至测试文件也受封闭域校验（仅 `test_workspace.lua` 有限白盒）。
   - `lua/pide/init.lua` + `lifecycle.lua` 实现自底向上注册初始化、精确逆序 `reset_all`，通过回调注入保持零循环依赖。
2. **数据一致性与跨平台基础设施过硬**：
   - `workspace/fs.lua`（原子写 + Windows `EPERM/EBUSY` 重试）、`workspace/lock.lua`（`"wx"` 独占创建 + PID/hostname/nonce 单写者锁 + 损坏锁宽限期防抢锁）。
   - `process.lua`（POSIX 进程组 + Windows Job Object + Linux `/proc/<pid>/stat` / Windows FFI `GetProcessTimes` `start_token` 防 PID 复用误杀 + `.cmd` verbatim shim）。
   - `ui/buffers.lua`（500 行懒加载窗口、`>2000` 行局部关闭 Treesitter 与折叠不污染 `vim.go.foldenable`、40ms 尾流节流），并有 `tests/test_perf_transcript.lua` 量化基准（5,202 行、200 chunk/s、0 次全量重绘）。
3. **测试可注入性与安全意识优秀**：`pr/gh.lua` 可注入 runner、高危写操作全走 `authorized = true` Fail-Closed、`comments/protocol.lua` 注意到 Lua byte class 破坏 UTF-8 多字节前缀的坑、`subagents/autonomy.lua` 双语高危词与结构化 flag 检测。

### 3.3 发现的严重缺陷与架构隐患

#### P0-1：真实 Pi RPC 协议偏离与同步阻塞（被 `mock_pi.py` 掩盖）

对照本机真实 Pi 1.10.0 官方 RPC 文档（`rpc.md`、`rpc-commands.md`、`json.md`），发现 5 处高危协议断层：

1. **`agent_end` 被误当成会话级结束，缺失 `agent_settled` 与 `willRetry`**：
   - Pi 规范：`agent_end` 只结束一轮底层 agent run，之后仍可能自动触发重试（529/限流）、溢出自动压缩、或消费排队 steer/follow-up；**只有 `agent_settled` 才表示 Pi 不再自动继续**，且 `aborted` 字段位于 `agent_settled`（`agent_end` 的字段是 `messages` 与 `willRetry`）。
   - 现状：`lua/pide/thread/runtime.lua:348-371`、`runtime.lua:606`（`run_ephemeral`）与 `lua/pide/subagents/native.lua` 均在 `agent_end` 就置 `pi_streaming = false` 并切 `idle`/`unread`，全仓库对 `agent_settled`、`willRetry`、`compaction_start`、`compaction_end`、`auto_retry_start`、`auto_retry_end`、`queue_update` 的匹配数为 **0**。真实模型遇到限流重试或自动压缩时，状态机必定错乱并与 Pi 发生队列竞态。
2. **`compact` 与 `run_ephemeral` 同步冻结 Neovim 主线程且超时不切实际**：
   - `lua/pide/thread/runtime.lua:586`：`client:call_sync("compact", 5000)` 用 5 秒 `vim.wait` 同步等待 LLM 压缩。真实大模型压缩动辄 10–30 秒，几乎必然超时失败并卡死 Neovim 5 秒。
   - `lua/pide/thread/runtime.lua:775-830`：`run_ephemeral`（被 `merge/synthesizer.lua:66` 与 `pr/body.lua:534` 调用）同步新起 `pi --mode rpc` 并 `vim.wait` 最多 15 秒等待 LLM 响应，期间整个编辑器无响应。
   - `lua/pide/thread/runtime.lua:522`：`client:call_sync("prompt", 5000, ...)` 若触发扩展命令内部弹 `extension_ui_request`，在用户点击确认前 5 秒即报 `rpc timeout`。
3. **`tool_execution_end` 路径提取与真实 Pi 载荷不符**：
   - `lua/pide/thread/runtime.lua:332` 读 `ev.result.path`，但真实 Pi 的 `tool_execution_end.result` 结构是 `{ content = [...], details = {...} }`，并无 `result.path`（路径在 `tool_execution_start.args.path`）。导致 `path` 恒为 `nil`，每次工具调用（包含只读 `read`/`grep`/`ls`）都退化为全工作区 buffer 扫描刷新。
4. **Steer 模式未同步 Pi**：`pide` 从未发送 `set_steering_mode`，但 PRD §5.2 假定默认合并消费全部 Steer。
5. **会话标题未同步 Pi**：Pi RPC 提供 `set_session_name`，但 Phase 2 及 Phase 3 `thread.rename` 均未同步调用。

#### P0-2：`tabline.render()` 每次重绘同步执行 4–5 个 `git` 子进程

- 链路：`lua/pide/ui/tabline.lua:249`（`vim.o.tabline = "%!v:lua.require'pide.ui'._render_tabline()"`）→ `tabline.lua:684` `workspace.get_status(ws.id)` → `lua/pide/workspace/lifecycle.lua:110-163` `compute_git_status(ws)`。
- `compute_git_status` 无任何缓存、无异步机制，每次调用直接同步执行最多 5 次 `vim.system({ "git", ... }):wait()`（`rev-parse HEAD`、`status --porcelain`、`rev-parse --verify`、`rev-parse @{upstream}`、`rev-list --left-right --count`）。
- 任何 `:redrawtabline`、切窗口、缩放或状态变更都会在 Neovim 主循环同步派生 4–5 个 git 进程，在大仓和 Windows 上会造成严重界面卡顿。

#### P0-3：Day-0 启动断层（无打开/创建 Workspace 的用户入口）

- `plugin/pide.lua` 注册了 `Attach`/`Rename`/`Archive`/`Restore`/`Handoff` 5 个 Workspace 命令，但**缺少最基本的 `:PideWorkspaceOpen` 与 `:PideWorkspaceNew`（Create Managed）**；`pide.setup()` 也不会自动打开当前 Git 仓库。
- 未用 Lua 手动调用 `workspace.open_default(...)` 时，按 `<leader>aa`（`lua/pide/keys.lua:23`）调用 `ui.open_thread()` 返回 `nil, "no active workspace"`，返回值被直接丢弃，**用户按下快捷键什么也没发生、也没有任何错误提示**。

#### P1-1：阶段二代码中 3 个已确认的真实 Bug

1. **Agent `pide-plan-patch` 绕过 Step Auto-Commit 与 PR Report**：
   - `lua/pide/thread/init.lua:1306-1342` 的 `M.apply_plan_patch` 在 `commit_plan(th, result.plan)` 后**漏掉了 `run_plan_lifecycle_hooks(th, prev_plan, result.plan)`**（对比 `M.set_plan:1302`、`M.record_plan_step:1362`、`M.reopen_plan_step:1387` 均有调用）。
   - 后果：Agent 自主通过 `pide-plan-patch` 推进步骤到 `in_progress` / `done` 时，既不会采集 step baseline，也不会触发自动 commit 和 `plan_pr_report_ready`！
2. **Subagent 创建 UI 暴露底层必然拒绝的 `context_mode`**：
   - `lua/pide/ui/subagent_create.lua:25` 提供 `CONTEXT_MODE_ORDER = { "fresh", "fork", "compact" }` 供用户选择；但 `lua/pide/subagents/native.lua:625,838` 硬编码 `context_modes = { "fresh" }` 并直接返回 `"unsupported context_mode"`，UI 未按 `subagents.capabilities().optional.context_modes` 过滤选项。
3. **`ui/floats.lua` 句柄表清理变量名笔误**：
   - `lua/pide/ui/floats.lua:55` 写成 `if #list == 0 then handles_by_tab[tab] = nil end`——其中 `list` 是顶部 `require("pide.ui.list")` 模块表（非数组，`#list` 恒为 0），本意应是 `if #handles == 0`。当同一 Tabpage 打开多个浮窗时，关闭任一个就会清空该 Tab 的浮窗跟踪表，造成 `TabClosed` 泄漏。
4. **小瑕疵**：`lua/pide/ui/panel.lua:140` 注释混入中文（违背 `AGENTS.md` 全英文注释规范）；`lua/pide/thread/adopt.lua:142-161` 漏挂 `extension_ui_response`（阶段三计划已发现）。

#### P2-1：巨文件膨胀、测试耗时与 CI 缺口

- **巨文件（God Modules）**：10 个文件超过 1,000 行，其中 `lua/pide/thread/init.lua` 门面高达 **1,932 行、63 个公开函数**（承载了生命周期、队列、Plan、Patch、Step Commit、附件、事件总线的全部编排），`lua/pide/ui/subagent_create.lua` 高达 **1,826 行**。随着阶段三再增功能，`thread/init.lua` 很容易突破 2,300+ 行。
- **测试反馈慢**：`make test` 串行跑 21 个测试套件耗时约 **5 分钟**（高频启停 `python3 mock_pi.py` 与真实 `git` 仓库），不利于快速迭代。
- **CI 门禁缺口**：`.github/workflows/ci.yml` 仅执行 `make test`，**未运行 `make check`（`luacheck` + `stylua --check`）**，且尚无任何针对真实 `pi --mode rpc` 的可选契约冒烟测试。

---

## 4. Phase 3 实施计划评审（`./doc/plans/phase3.md`）

### 4.1 做得非常好的地方

1. **战略定力极强**：清晰划出 5 项非目标（不做 ACP、Spec Graph、内置 Skills、Scratch Workspace、`pi-subagents` adapter），避免被次要愿景拖垮。
2. **模块边界与架构纪律清醒**：
   - D1 坚持不新增顶层域、保持 `arch_guard` 既有 DAG、`ui(30)`/`workspace(10)` 绝不直引 `pr(50)` 而走 L4 `init.lua` 回调注入。
   - 明确将新能力拆到 9 个独立子模块，禁止继续往 `review/session.lua`、`thread/runtime.lua`、`ui/views.lua`、`pr/init.lua` 塞代码。
3. **关键安全与状态语义设计扎实**：
   - D3（Reviewer 需求四级 Fallback + 严禁向只读 Reviewer 泄露 `pide-plan-patch` 协议指令）。
   - D4（后台 Thread `needs_input` 绝不抢代码焦点，新 Steer/Follow-up 自动取消挂起弹窗）。
   - D6（Queue 删除/清空/改道严守 `queue.system` 零破坏）。
   - D7（`thread.delete` 默认保留被谱系引用的 `.pide/sessions/*.jsonl`）。
   - D9/D10（PR 单次拉取默认不自动轮询、CI green ≠ 可 merge 独立核查、全部写操作 Fail-Closed、远端 PR review comments 导入复用 `[C-<id>]`）。
   - D12（Default/External 永不自动 Settled、脏工作区/活跃任务阻断自动 Settled）。

### 4.2 计划中的硬伤、盲区与必须修改项

#### 1. 【P0 — 必须立刻修正】P3-2（Extension UI）字段契约与真实 Pi RPC 不一致

`doc/plans/phase3.md` 的 D5 与 P3-2a 把 Pi `extension_ui_request` 的非阻塞字段写错了，必须按 Pi 官方 `rpc-extension-ui.md` 立即更正，否则写出来的代码与 `mock_pi.py` 都会与真实 Pi 不兼容：

| 方法 | `phase3.md` 当前描述（错误/偏差） | 真实 Pi RPC 载荷（`rpc-extension-ui.md`） |
| --- | --- | --- |
| `notify` | `level`（`info`/`warn`/`error`） | `notifyType`: `"info" \| "warning" \| "error"` + `message`（缺省 `"info"`） |
| `setStatus` | `(thread_id, key)` / `value` | `statusKey`: string，`statusText`: string \| undefined（省略或 nil 清除） |
| `setWidget` | `(thread_id, key)` / `value` | `widgetKey`: string，`widgetLines`: string[] \| undefined，`widgetPlacement`: `"aboveEditor" \| "belowEditor"` |
| `set_editor_text` | 未明确字段名（易误读为 `value`） | `text`: string |
| `select` | 侧重 `{ label, value, description }` | RPC 主格式为 `options: string[]`（可向下兼容对象数组） |
| 全部 4 类 Dialog | 未提及 `timeout` 语义 | 可含 `timeout`（ms）；Pi 端超时自动 resolve 且不发取消事件，客户端在收到后续 `turn_start`/`message_update`/`agent_end`/`agent_settled` 时须自动关窗且不补发迟到 response |

#### 2. 【P0 — 遗漏前置批次】缺少“真机 Pi 对齐 + 现有 P0 修复”前置里程碑

Plan 直接从 P3-1 新功能开干，完全没有包含对阶段一/二已暴露的 P0 问题收口：
- **全局不变量 #3 自相矛盾**：Plan 要求 `tabline` 渲染路径永不跑同步外部命令，但现有 `tabline.lua:684` 每次重绘都在同步跑 4–5 个 `git` 进程！必须在 P3-4a 之前（最好在 P3-0）先把 `workspace.get_status` 改成异步缓存。
- **Pi 真实协议收口**：若不把 `agent_settled` / `willRetry` / `compaction_start&end` / `auto_retry_start&end`、`compact` 异步化（替换 5s 同步 `call_sync`）、`run_ephemeral` 异步化（替换 15s 同步阻塞）以及 `tool_execution_start.args.path` 跟踪补齐，阶段三的「Pi 完整交付闭环」在真实 Pi 上依然脆弱。
- **Day-0 入口 + Thread 返回键 + 阶段二 3 个 Bug**：需在进入 P3-1 前集中清理。

#### 3. 【P1 — 交互矛盾】D12 Workspace Settled 的“tabline 折叠/降噪”与当前 Tabline 结构不匹配

- D12 写：“`settled`……在 tabline 折叠/降噪展示并可一键恢复或再激活”。
- **现实**：`lua/pide/ui/tabline.lua:680-689` **只渲染当前 Workspace 的 buffer 页签**，根本没有渲染 Workspace 列表！
  - 若 Settled 保留 Tabpage，它依然占着 `gt/gT` 切换位，只是切过去时右上角多显示 `[settled]`，谈不上折叠降噪；
  - 若 Settled 像 `archived` 一样关闭 Tabpage，它在 tabline 上彻底不可见，无从“一键恢复”。
- **修正建议**：明确 Settled 是否关闭 Tabpage，并新增一个轻量 `:PideWorkspaces`（或在 Left Nav 增加 `Threads ⇄ Workspaces` 切页）统一展示 Active / Settled / Archived Workspace 及其 branch、PR/CI 徽章、活跃任务，提供一键切换/Park/恢复/创建。

#### 4. 【P1 — 键位冲突与人体工学问题】

- **P3-3c Composer 的 `<C-x>f/b/d/g` 与 Vim 原生 Insert 补全冲突**：
  - Composer 是普通可编辑 buffer，在 Insert 模式下 `<C-x>` 是 Vim 原生补全前缀（`<C-x><C-f>` 文件名补全、`<C-x><C-d>` 宏补全、`<C-x><C-l>` 行补全），且项目默认 `composer_send_fallback = "<C-x><CR>"` 已占用 `<C-x>`。在 Composer 绑定 `<C-x>f/b/d/g/r` 不仅破坏 Vim Insert 补全，还会与 `<C-x><CR>` 共享前缀触发按键等待延迟。
  - **建议**：改为 Normal 模式局部键（如 `gf`/`@` 或 `a` 打开统一上下文选择器）+ Insert 模式下的 `@` 补全或 `⋯` 菜单入口，保留 `<C-x>` 原生干净。
- **D2 `<leader>a` 键位重排频率倒挂**：
  - 把高频侧栏开关（`r` Comment Dock、`l` Left Nav）改成需要 Shift 的 `R`/`L`，把低频 `:PideReviewRun` 放到小写 `r`，增加高频操作负担并打破老用户习惯。建议重新评估：保留 `r` = Comment Dock、`l` = Left Nav，将 `d` = Diff、`R` = AI Review（或明确在变更日志中说明选择左右对称 `L`/`R` 的取舍）。

#### 5. 【P1 — 多处子任务缺少关键细节约定】

1. **P3-3b `thread.delete` 缺级联引用处理**：
   - 未定义删除 Thread 后，若被删 Thread 正显示在当前主窗口如何安全切走（先解 `winfixbuf` 再切其他 tab，避免留空窗或抛 `E1513`）；
   - 未定义 Comment 的 `target_thread_id`、`ReviewRun.thread_id` 及 Comment Dock 的目标选择器指向已删除 Thread 时的兜底提示与自动退回 Active Thread。
2. **P3-3c `composer_refs` 缺快照时机与 Transcript 展示边界**：
   - 未定义 `git:diff`、`diagnostics` 是“加入时快照”还是“发送时实时采集”；
   - 未定义发送成功后清空 `th.composer_refs`；
   - 未定义展开后的 12KB 上下文块如何在 transcript buffer 中渲染（若原样落进 Markdown 正文，一次提问就淹没整个会话流，应做折叠摘要或独立 metadata 展示）。
3. **P3-4b PR Review Comments 的 API 选型有误导**：
   - 风险 #3 提到“优先 `gh pr view --json reviews,comments`”，但该命令**只返回顶层 PR comments 与 review summary，拿不到代码行级 review threads 及 `isResolved` 字段**。要完整实现 D10，必须直接定型为 `gh api graphql` 查询 `pullRequest.reviewThreads(first: 100)`（含 `isResolved`、`path`、`line`、`originalLine`、`diffHunk`、`comments`），并处理分页与只读权限降级。
4. **P3-4c `pr.media_uploader` 安全边界与 `sync_base` 冲突语义**：
   - `pr.media_uploader` 接受外部命令模板 `string[]` 时，应明文禁止走 shell 字符串拼接（只允许 argv 数组占位符替换如 `"{path}"`，经 `process.spawn` 直接执行并带超时），防范含特殊字符路径导致命令注入。
   - `sync_base` 遇到冲突时应明确保留 git 冲突现场让用户/Thread 处理，绝不静默 `git merge --abort`。
5. **P3-1c 防再造巨型浮窗**：
   - `review/run_ui.lua` 要编辑 Scope / Axes / 需求来源 / Model / Thinking，切忌照抄 1,826 行的 `ui/subagent_create.lua`；应先在 `ui/floats.lua` 抽出一层轻量表单浮窗 helper，控制 `review/run_ui.lua` 体量在 ~400 行以内。

---

## 5. 行动建议与修订后的阶段三路线图

### 5.1 必须最先处理的清单（建议增设 **P3-0：真机对齐与底座加固**）

在启动 P3-1 ~ P3-4 新功能之前，建议花 1 个短迭代完成以下高杠杆修复：

1. **真实 Pi RPC 协议对齐（P0）**：
   - `thread/runtime.lua` & `subagents/native.lua`：处理 `agent_settled`（含 `aborted`）、`agent_end.willRetry`、`compaction_start`/`compaction_end`、`auto_retry_start`/`auto_retry_end`、`queue_update`；
   - 将 `compact` 改为异步 RPC（去掉 5s 同步 `call_sync`），给 `run_ephemeral`（Merge 摘要 / PR 撰稿）提供异步回调版本或可取消进度浮窗，避免冻结 Neovim；
   - 在 `tool_execution_start` 记录 `toolCallId -> args.path`，供 `tool_execution_end` 精准刷新单文件；
   - 用本机真实 `pi --mode rpc` 跑通一次端到端冒烟，并同步升级 `tests/mock_pi.py` 使之严格匹配真实 Pi 协议。
2. **消除 `tabline` 同步 git 风暴（P0）**：
   - 在 `workspace/lifecycle.lua` 新增异步刷新的 git status 缓存（由 `BufWritePost`、`FocusGained`、`tool_execution_end`、workspace 切换触发异步刷新，带 single-flight 与防抖），`tabline.render()` 只做零阻塞内存读取。
3. **补齐 Day-0 入口与键盘返回闭环（P0）**：
   - 注册 `:PideWorkspaceOpen [path]`、`:PideWorkspaceNew [branch]`（及可选 `workspace.auto_open_cwd`）；
   - 无活跃 Workspace 时按 `<leader>aa` 等快捷键给出明确引导通知（或提示一键打开当前仓库），不再静默失败；
   - 解决 Thread Buffer `winfixbuf` 返回代码问题（`<leader>aa` 在 Thread 内 toggle 回上一文件页签 + 提供轻量 peer tab 切换键）。
4. **修复已确认的 3 个阶段二 Bug + 补齐 CI 门禁（P1）**：
   - `thread/init.lua`：`M.apply_plan_patch` 补调 `run_plan_lifecycle_hooks`（并补对应单测）；
   - `ui/subagent_create.lua`：按 `subagents.capabilities().optional.context_modes` 过滤选项（不再暴露必失败的 `fork`/`compact`），并明确 PRD §8.2 的角色/模式范围；
   - `ui/floats.lua:55`：修复 `#list == 0` → `#handles == 0`；
   - `ui/panel.lua:140`：中文注释改英文；
   - `.github/workflows/ci.yml`：增加 `make check` job。

### 5.2 调整后的 Phase 3 执行顺序与范围建议

| 批次 | 主题 | 关键调整 |
| --- | --- | --- |
| **P3-0（新增）** | **底座加固与真机 Pi 对齐** | Pi RPC 协议对齐、`tabline` 异步 git 缓存、`:PideWorkspaceOpen/New`、Thread 返回代码、3 个阶段二 Bug 修复、CI 加 `make check`。 |
| **P3-2（提前）** | **通用 Extension UI** | **按真实 Pi `rpc-extension-ui.md` 字段重写契约**（`notifyType`、`statusKey/statusText`、`widgetKey/widgetLines/widgetPlacement`、`text`、`timeout`）；直接解锁用户已有 Pi 扩展生态，用户感知价值最高。 |
| **P3-1** | **AI Reviewer 交互闭环** | 复用轻量表单 helper 实现 `review/run_ui.lua`；重新拍板 `<leader>a` 大小写分配（避免高频 `r`/`l` 倒挂）。 |
| **P3-3** | **Queue / Thread / Composer 补齐** | 明确 `thread.delete` 级联清理；避开 Insert `<C-x>` 补全冲突；明确 `composer_refs` 采样时机、清空与 transcript 折叠展示；同步 `set_session_name`。 |
| **P3-4A** | **PR 状态、Review Comments 与 CI 排障** | 定型 `gh api graphql` 拉取行级 `reviewThreads`；落地 tabline 异步 PR/CI 徽章、`:PidePrStatus` 面板、Review Comments 去重导入 `[C-<id>]`、CI 失败排查。 |
| **P3-4B** | **PR 终态授权交付 + Workspace Settled** | 落地 `sync_base` / `update` / `ready` / `merge` / `reopen` / `delete_remote_branch` / 安全 `media_uploader`；落地 Settled 生命周期并**配齐 `:PideWorkspaces` 总览视图**解决“折叠/降噪与一键恢复”的展示缺口。 |

### 5.3 长期架构健康建议（不阻塞 Phase 3，但建议随手收敛）

- **给 `thread/init.lua`（1,932 行）瘦身**：在阶段三向 `thread/` 加 Queue/Rename/Delete 时，先把 Plan/Step-Commit 编排逻辑下沉到 `thread/plan_lifecycle.lua`，让 `thread/init.lua` 回归真正的薄门面（目标 `< 600` 行）。
- **测试并行化**：`tests/run.lua` 目前串行跑 21 个独立 headless nvim 进程耗时 ~5 分钟；由于每个测试文件使用独立临时目录，只需在 `Makefile` / `tests/run.lua` 中按 CPU 核数（如 4 并发）并行执行，即可把完整验证缩短到 ~1 分钟以内。
- **治理 `doc/ui.html`**：在 P3-1 / P3-2 期间决定是将其同步升级为最新规格，还是标为历史原型以 `doc/prd.md` + `doc/pide.txt` 为准，消除当前多处文档冲突。
