# pide.nvim 综合评审

**评审版本**　`99acfe3`，实现基线 `22227d8`。覆盖 [PRD](../prd.md)、[交互原型](../ui.html)、阶段一和二现有实现、[阶段三计划](phase3.md)。代码位置以评审版本为准，Lua 模块省略 `lua/pide/` 前缀。列出多段行号时，链接定位到第一段。

**结论**　保留产品方向和现有分层。阶段一的评论、会话和工作区值得继续投入，但必须先解决重开丢历史、跨仓库误回滚和重复执行。阶段二构建了较完整的执行能力，审查输入和提交归属仍会失真。阶段三建议有条件立项，先修运行时和数据问题，再扩大可触发的操作。当前版本不宜作为重要项目唯一的工作记录，尤其是草稿和评论。

**综合评分（满分 10 分）**　需求设计 8 分，交互设计 7 分，阶段一、二的功能实现 6 分，架构 8 分，阶段三计划 7 分。评分反映各项的成熟度，发布决策以问题严重程度和回归结果为准。

| 评审项 | 值得保留 | 限制下一阶段的主要问题 |
| --- | --- | --- |
| 需求 | 以代码和证据为主线，评论是可追踪对象，合并上下文与同步代码分开 | 未定义用户操作与底层事件的对应关系，部分承诺缺验收 |
| 交互 | 双 Buffer、统一评论侧栏、显式跳转、逐步合并预览 | 首次进入缺少指引，原型键位、窗口模型、窄屏表现不一致 |
| 阶段一 | 原生编辑、锚点、独立队列、历史和草稿存储 | 恢复入口未接通，多轮工具调用的最终答复丢失 |
| 阶段二 | 真实谱系、增量审查基线、计划修订、显式 PR 授权 | 审查对象、实际执行树与用户确认的提交可能不一致 |
| 阶段三 | 聚焦 Pi、复用已有域、显式 Watch、区分 Settled 与 Archive | 依赖排序、并发语义和验收需要重写，PR 批次范围过大 |

优先级按用户后果划分。P0 表示普通路径可能丢失或改写其他工作区的记录，应阻止发布。P1 表示可信执行或审查结果可能错误，应阻止扩大相关能力。P2 表示体验、维护或较窄路径上的问题。

## 1. 需求设计

### 1.1 哪些需求值得坚持

- **主线有辨识度。** §1.1、§6、§13.2 把读原文、写草稿、跨文件选一批、交给指定 Thread、逐条核对结果串起来。保留原文快照、锚点变更、追加消息、人工 Resolved 四个独立概念，能回答“针对哪一版、谁改过、谁确认”。这是适合优先打磨的差异化路径。
- **对象划分合理。** §2、§8.4、§9.2 区分 Project、Workspace、Thread、Branch 和后台命令。只合并上下文，不隐式移动代码，能让并行实验有明确的交付边界。建议保留混合来源的真实谱系和 Handoff 降级机制。
- **技术约束与用户习惯匹配。** §12 保护未保存修改，保留原生操作符、分屏与代码窗口，适合已经使用 Neovim 的工程师。聚焦 Pi 和 Git 能有效控制第一版的支持面。

### 1.2 应补齐的产品决定

| 位置 | 需要明确的事 | 验收建议 |
| --- | --- | --- |
| [`prd.md:51–55,144–150`](../prd.md#L51-L55) | 阶段二已写“完整 Workspace 生命周期”，阶段三又包含 Settled。恢复历史、重接活进程、重新派发任务也是三件事 | 明确各期的用户入口，区分窗口隐藏、进程退出、崩溃和只读重开。重开后可以核对原始记录，未确认的操作不自动重放 |
| [`prd.md:65,179–182,199–200,228,253`](../prd.md#L65) | 一次评论批次可能经过多个模型轮次与工具调用。首轮结束、最终答复、用户确认需要独立定义 | 一条有两次工具调用的任务只在最终答复后进入待确认。撤回、拒绝、超时、局部缺失标签、错误和中断均有明确可见的结果与恢复方式 |
| [`prd.md:99–101,292–306,610`](../prd.md#L99-L101) | 默认独立 worktree 与未提交代码无法直接带入新树之间存在冲突。现在会降级到当前树，见 [`subagents/workspace_select.lua:355–365,431–442`](../../lua/pide/subagents/workspace_select.lua#L355-L365) | 区分只读审查和可写任务。可写任务在创建前显示实际执行目录、共享写入者及冲突文件。对降级可选择显式确认共享或先处理 WIP |
| [`prd.md:409–416,432–437`](../prd.md#L409-L416) | 单一 `in_progress` 和多项并行可以共存。需要说明哪个执行者拥有步骤，谁确认独立 worktree 的结果已被接纳 | 主 Thread 最多一个本地进行项，多个 `delegated` 分别绑定 run、worktree 与修订。委派完成、代码已整合、结果已验证分开记录 |
| [`prd.md:246–249,381–403,580–626`](../prd.md#L246-L249) | 对评论动作的验收很细，对真实审查质量、PR 写入、CI、Settled 与 Extension UI 的失败验收较少 | 以历史提交、同名仓库、真实扩展、过期授权、重启恢复分别建场景。记录从首次启动到第一条评论所需步骤、撤回误执行数、错误工作区写入数、审查快照匹配情况和窗口焦点是否保持 |

建议把 §14 变成按工作流组织的验收表，每项列明入口、前置状态、预期界面、持久化结果和失败后可做的下一步。命令或 Lua 函数存在只说明实现了一部分能力。

## 2. 交互设计

**合理的部分**　右侧只放评论摘要，`j/k` 移动不跳文件，`Enter` 再确认定位，长内容回到宽主区。双 Buffer 让输入、历史和编辑命令各自清楚。队列属于当前 Thread，后台命令属于 Workspace，Shelf 分页合适。三步 Merge 显示目标工作区和上下文来源，保留预览有助于避免选错目标。

| 问题 | 观察 | 建议 |
| --- | --- | --- |
| 初次进入 | 实测只执行 `setup()` 后，`<leader>aa` 没有可见反馈。[`ui/tabline.lua:437–442`](../../lua/pide/ui/tabline.lua#L437-L442) 返回 `no active workspace`，[`keys.lua:20–26`](../../lua/pide/keys.lua#L20-L26) 丢弃错误。[`README.md:47–66`](../../README.md#L47-L66) 的 Default 和创建 Managed 依赖 Lua 示例。原型预置已有工作区和会话 | 未绑定目录时给出显式选择或指引，说明 Default、Managed、External 的写入位置。保留用户显式选 Default 的原则 |
| 按键与作用域 | 原型 [`ui.html:2877–2885`](../ui.html#L2877-L2885) 展示 `ar` 和 `ap`，但 [`ui.html:3110–3125`](../ui.html#L3110-L3125) 没有对应分支。浏览器按两个序列均无动作。[`ui.html:3133–3139`](../ui.html#L3133-L3139) 只允许在代码和 Diff 启动前缀，在 Thread 按 `Space a q` 会触发局部 `a`，侧栏被切换。[`ui.html:1980,2653`](../ui.html#L1980) 仍提示旧键 `ar` | 将帮助和动作绑定到同一份键表，未模拟动作明确标注。迁移时考虑保留旧评论键或短期显示迁移提示。旧键改成 AI 审查时务必先预览、清楚标出范围和模型，避免肌肉记忆导致误启动 |
| 窄屏 Diff | 浏览器从 1400px 缩到 760px 后，`state.totalCols` 仍为 140，两个代码窗各 182px，Dock 占 356px。[`ui.html:978,1209–1255`](../ui.html#L978) 的列数没有接入实际尺寸。 | 提供 80、100、140 列切换或按等宽字宽换算。验证 Dock 开关后仍能读文件、换边及返回。Lua 实现的 [`review/session.lua:191–215`](../../lua/pide/review/session.lua#L191-L215) 另有宽度计算和测试，此处是原型问题 |
| 用户如何返回 | [`prd.md:446,488–492`](../prd.md#L446) 定义 Workspace 对应原生 Tabpage。原型 [`ui.html:2121–2145`](../ui.html#L2121-L2145) 混排工作区、独立 Tabpage 和 Thread，还写着“默认原地切换工作区”。[`ui.html:3182–3206`](../ui.html#L3182-L3206) 的 `a` 打开评论，实际 [`README.md:127`](../../README.md#L127) 为图片 | 统一两层导航。展示当前 Workspace 与分支，文件、Thread 和 Diff 在内部切换。补上从 Thread 回原文件的纯键盘路径以及返回后的光标、选择和未保存修改 |
| 可执行的选项 | [`ui/subagent_create.lua:1034–1049`](../../lua/pide/ui/subagent_create.lua#L1034-L1049) 可选 fresh、fork、compact，但当前原生执行端只接受 fresh，见 [`subagents/native.lua:625,837–840`](../../lua/pide/subagents/native.lua#L625) | 按执行端能力筛选或禁用，解释如何走独立 Fork。已有 Thread Fork 能力与子代理上下文模式分开描述 |

建议原型下一轮只补三个高风险流程。第一条从空项目到首批评论，第二条从后台确认到恢复原编辑位置，第三条从选定修订到复审后确认 PR。每条都要能进入、取消、返回并核对实际目标。

## 3. 阶段一、二的实现与架构

### Standards　架构与项目规范

**保留的设计。** 依赖层级与封闭域有可执行的 [`tests/arch_guard.lua`](../../tests/arch_guard.lua) 约束。[`init.lua:80–149`](../../lua/pide/init.lua#L80-L149) 统一注册生命周期，[`ui/panel.lua`](../../lua/pide/ui/panel.lua)、[`ui/list.lua`](../../lua/pide/ui/list.lua) 将窗口与列表共性集中处理。[`merge/lineage.lua`](../../lua/pide/merge/lineage.lua) 和 [`merge/execute.lua`](../../lua/pide/merge/execute.lua) 把谱系分析与落地拆开。[`review/snapshot.lua:12–46`](../../lua/pide/review/snapshot.lua#L12-L46) 使用临时索引保留未提交变更快照，[`pr/gh.lua:70–90`](../../lua/pide/pr/gh.lua#L70-L90) 允许测试替换外部命令。这些机制都有真实调用者和测试价值。

**两项规范对齐问题**

1. **组合根。** 按 [`AGENTS.md:7`](../../AGENTS.md#L7)，跨域回调在组合根注入。[`thread/init.lua:275–288`](../../lua/pide/thread/init.lua#L275-L288) 等第一次建线程或恢复时才注册全局状态提供函数，[`init.lua:46–64`](../../lua/pide/init.lua#L46-L64) 同时注入另一套活跃任务查询。[`workspace/init.lua:512–518`](../../lua/pide/workspace/init.lua#L512-L518) 在任一工作区建首条线程后，所有工作区都会切换到读取内存。建议统一注册，并明确“没有线程”和“还未加载”的区别。未读和正在执行仍应分别展示。
2. **用户文档。** [`README.md:183`](../../README.md#L183) 和 [`doc/pide.txt:343`](../pide.txt#L343) 把 `pi-subagents` 列为可选执行端。[`subagents/provider.lua:40–42,169–184`](../../lua/pide/subagents/provider.lua#L40-L42) 只内置注册 `pide`，选择未注册的执行端会告警并回退。按 [`AGENTS.md`](../../AGENTS.md) 的文档规则，应区分扩展检测、共存、真正执行和回退。现阶段的 Reviewer 引擎入口也应与普通 Diff 浏览区分开。

**四项架构判断**

1. **状态变化的后果分散。** [`thread/init.lua`](../../lua/pide/thread/init.lua) 有 1,932 行，长度本身不构成缺陷。实际问题是 `set_plan`、`apply_plan_patch`、`record_plan_step` 和重开步骤需要各自记得触发 Git 基线、报告、持久化与事件。建议一个模块统一处理每次修订的前后差异，由调用方明确是否允许提交。记录事实与发起写操作需要独立授权语义。
2. **恢复与首次写入缺乏共同约束。** 原子文件写防止半截 JSON，无法判断写入方是否持有完整数据。建议 Workspace 打开时明确加载次序，按域记录加载完成或失败。恢复索引可与启动 Pi 进程分开，避免一次重开所有历史会话。保存时传播 [`thread/store.lua:172–192`](../../lua/pide/thread/store.lua#L172-L192) 当前忽略的写入错误。退出时先保存再释放状态，旧回调应失效。
3. **重复的工作区选择逻辑。** [`thread/init.lua:365`](../../lua/pide/thread/init.lua#L365)、[`background/supervisor.lua:397`](../../lua/pide/background/supervisor.lua#L397)、[`pr/init.lua:104,238`](../../lua/pide/pr/init.lua#L104) 等使用 `id and workspace.get(id) or workspace.current()`。实测无效 ID 在当前工作区建了线程。对有副作用的命令，建议统一解析，只有省略 ID 才使用当前目录。恢复后的身份校验还需比对实际项目、工作目录。
4. **渲染路径存在同步开销。** [`ui/tabline.lua:681`](../../lua/pide/ui/tabline.lua#L681) → [`workspace/lifecycle.lua:109–144,167–168`](../../lua/pide/workspace/lifecycle.lua#L109-L144) → [`util.lua:264`](../../lua/pide/util.lua#L264) 每次重绘都同步等待 Git。小型临时仓库连调十次 `_render_tabline()`，启动 50 个 Git 进程，单次约 22–32ms。耗时仅供参考，具体数值依赖设备和仓库规模。[`ui/views.lua:161`](../../lua/pide/ui/views.lua#L161) 还会触发会话探测。建议把本地 Git 状态和扩展探测也纳入缓存，渲染只读快照，测试重复渲染期间外部进程数为零。

### Spec　关键行为与 PRD 的差距

以下按独立修复点组织。“实测”涵盖临时 Git 仓库、无界面 Neovim、项目 mock Pi、指定失败注入或替身。阶段三才计划交付的功能不计入前两阶段缺陷。

#### P0　发布阻断

**F1　正常重开后的首次写入覆盖旧索引。** [`prd.md:55,148`](../prd.md#L55) 要求“重开后重新读取持久历史”。实测两个独立 Neovim 进程先后 `setup → open_default` 同一 Git 仓库。第一个存入一条 Thread 和一条评论。第二个读到 0 条和 0 条，新建后 `threads.json`、`comments.json` 各只剩第二份记录，评论又从 C-1 开始。这里证实的是索引、草稿及评论记录的覆盖，未观察到 Pi 会话 JSONL 被删除。

- [`workspace/init.lua:154–156`](../../lua/pide/workspace/init.lua#L154-L156) 发出打开事件。[`thread/init.lua:1905–1911`](../../lua/pide/thread/init.lua#L1905-L1911) 与 [`comments/init.lua:97–103`](../../lua/pide/comments/init.lua#L97-L103) 没有接入恢复。[`ui/tabline.lua:471–475`](../../lua/pide/ui/tabline.lua#L471-L475) 会自动创建，[`thread/init.lua:349–356`](../../lua/pide/thread/init.lua#L349-L356) 和 [`comments/state.lua:486–492,531`](../../lua/pide/comments/state.lua#L486-L492) 从当前内存写回。
- [`tests/test_thread.lua:281`](../../tests/test_thread.lua#L281)、[`tests/test_comments.lua:165–166`](../../tests/test_comments.lua#L165-L166) 手动调用了恢复函数，绕过普通用户入口。回归测试应启动两个独立进程，直接走 README 的路径，检查追加记录、损坏数据、只读打开和草稿恢复。

**F2　即使手动恢复，撤回也会改写其他仓库的已发送评论。** [`prd.md:110,172,200`](../prd.md#L110) 要求工作区隔离与已发送历史不可改写。实测两个目录都名为 repo。A 的 C-1 在队列中，B 的 C-1 已有答复。反序重开并显式恢复两边，撤回 A 的队首，A 仍为 sent，B 变成 draft。

- [`workspace/init.lua:45–47`](../../lua/pide/workspace/init.lua#L45-L47) 以名称和本次打开顺序生成 ID。[`thread/store.lua:46,71–74`](../../lua/pide/thread/store.lua#L46) 仅更新顶层 ws_id。[`comments/protocol.lua:36–41`](../../lua/pide/comments/protocol.lua#L36-L41) 优先采用上次进程保存的投递 ID，[`comments/dispatch.lua:228–236`](../../lua/pide/comments/dispatch.lua#L228-L236) 将回滚路由到错误工作区。
- 修复 F1 时一起覆盖此项。普通同区批次可据所属 Thread 重新绑定，显式跨区来源须验证稳定项目与目录身份。如果无法确认归属，保留原始记录、提示用户处理。旧格式迁移策略需单独评审。

#### P1　执行、审查和交付

**F3　清空失败后撤回显示成功，保留项重复执行。** [`prd.md:137–138,199–200`](../prd.md#L137-L138)。让 A、B 在运行中的 Thread 排队，把 mock 的 `clear_queue` 改成明确拒绝。撤回 A 返回成功并回填草稿，实际执行 A、B、B。对照组只执行 B。[`thread/init.lua:772–779`](../../lua/pide/thread/init.lua#L772-L779) 先移除本地项，[`thread/queue.lua:406–449`](../../lua/pide/thread/queue.lua#L406-L449) 忽略清空结果并重放，[`thread/init.lua:667–681`](../../lua/pide/thread/init.lua#L667-L681) 初次入队也没有处理拒绝。建议区分已确认、拒绝和结果未知。拒绝不重放，超时先核对，已消费项不回滚。用“执行次数、实际顺序、草稿、评论、系统结果”一起验收。

**F4　多轮工具调用后，评论保存的是中间进度。** [`prd.md:179–180,228,597`](../prd.md#L179-L180)。实测同一个请求先调用 read 并回复 `Checking app.lua`，第二轮才回复 `[C-1] Actual answer`。Thread 有最终答案，评论只保存 `Checking app.lua [Spec]`。[`thread/runtime.lua:190–215,326–327`](../../lua/pide/thread/runtime.lua#L190-L215) 每个 turn_end 都清除批次信息，[`comments/dispatch.lua:182–185`](../../lua/pide/comments/dispatch.lua#L182-L185) 随后忽略无 ID 的轮次。另一个实测中，立即执行的评论只广播 processing，`runtime_status` 为空，尚未回复便可 Resolved，最终答复被跳过。见 [`comments/dispatch.lua:163–175,196–202,357–363`](../../lua/pide/comments/dispatch.lua#L163-L175)。建议按投递批次保留关联直到得到可归档的最终结果，处理工具轮次、插话、排队消费和终止。状态写入与 UI 通知共用同一条路径。

**F5　打开工作区时清理规则可能删除正式证据。** [`prd.md:55,69,110`](../prd.md#L55)。临时仓库的 `.pide/artifacts/load.tmp.report.md` 在打开时被删除。[`workspace/storage.lua:16–35,299`](../../lua/pide/workspace/storage.lua#L16-L35) 会递归删除含 `.tmp.` 或以 `.tmp` 结尾的文件。[`workspace/fs.lua:82`](../../lua/pide/workspace/fs.lua#L82) 的实际临时名称更具体。只清理由存储模块生成并能可靠识别的文件。后台任务恢复时也建议先核对日志真实归属再裁剪，见 [`background/store.lua:68`](../../lua/pide/background/store.lua#L68)、[`background/supervisor.lua:747–750`](../../lua/pide/background/supervisor.lua#L747-L750)，后者为静态风险，未做破坏性测试。

**F6　Reviewer 实际拿到的代码可能与审查范围不符。** [`prd.md:237,246–249,255`](../prd.md#L237)。建 A、B、C 三次提交，B 引入问题，C 修好。指定 A..B，ReviewRun 正确记为 B，默认执行树实际检出 C，任务只含引用和路径，未带补丁，默认工具只有 read、grep、find、ls。见 [`review/reviewer.lua:15,478–492,593–604,621–657`](../../lua/pide/review/reviewer.lua#L15)、[`subagents/workspace_select.lua:528`](../../lua/pide/subagents/workspace_select.lua#L528)。建议由宿主导出选定两端的可读 diff 与必要文件快照，核验版本，超预算时明确展示遗漏范围。历史、未提交和增量复审应共享此语义。

**F7　形式正确的证据可以指向不存在的代码。** [`prd.md:249`](../prd.md#L249) 要求“只有能由代码、运行或明确规范支持的 finding 才进入正式问题列表”。实测 `ghost.lua:999` 被认作 must_fix，Finding 保留第 999 行，Comment 却被截到第 1 行并标为 anchored。[`review/reviewer.lua:159–161,214–225,736–758`](../../lua/pide/review/reviewer.lua#L159-L161) 只做格式检查，[`comments/store.lua:74,98–107`](../../lua/pide/comments/store.lua#L74) 对越界行做截断。对正式 finding 应检查所选版本、side、文件存在性和范围。不能核实的条目列为待核实，避免把解析成功等同于证据成立。

**F8　自动提交可能混入其他人的改动。** [`prd.md:434,613`](../prd.md#L434)。Linux 临时仓库中，由 mock Pi 编辑 app.lua，再由外部调整可执行位，完成步骤后自动提交同时包含 `100644 → 100755`。[`thread/step_commit.lua:271–277,623–643`](../../lua/pide/thread/step_commit.lua#L271-L277) 判断写入归属只比内容哈希，[`thread/step_commit.lua:975`](../../lua/pide/thread/step_commit.lua#L975) 暂存前记录完整指纹时权限已经改变。建议在工具写入归属确认时保存 Git 文件类型和模式，并核对最终提交内容。默认已启用自动提交，这项应优先修复。

**F9　Plan 的更新入口产生不同的审查历史。** [`prd.md:409,432–437`](../prd.md#L409)。实测 Agent 补丁成功切到 in_progress，之后记录写入却返回 `no active step baseline`，补丁完成后 PR 报告仍为空。UI 同一次更新把 A 完成并让 B 开始时，B 的基线拍在 A 提交之前，下一次正常提交可能被当成外部变化。已批准项目按普通状态编辑重开后再次提交，仍然只剩 revision 1，其中包含两个提交且沿用 approved。

- [`thread/init.lua:1183–1214,1301–1303,1326–1332,1374–1387`](../../lua/pide/thread/init.lua#L1183-L1214)、[`ui/plan_view.lua:386–389`](../../lua/pide/ui/plan_view.lua#L386-L389)、[`thread/step_commit.lua:863–880`](../../lua/pide/thread/step_commit.lua#L863-L880)。
- 统一转换规则，先完成旧步骤，再为新步骤保存基线。重开创建新修订并使旧报告失效。若 Agent 仅在工作完成后才发补丁，不能追认写入归属。自动提交与记录状态的授权策略应明确分开。

**F10　从界面派生子代理时，实际深度没有进入限制检查。** [`prd.md:293–305`](../prd.md#L293-L305)。实测设 `max_depth=1`，通过创建浮窗从子 Thread 再连续创建，三层记录都为 depth=1、parent_run_id=nil。[`ui/subagent_create.lua:1378–1406`](../../lua/pide/ui/subagent_create.lua#L1378-L1406) 只传 parent_thread_id，[`subagents/limits.lua:87–115`](../../lua/pide/subagents/limits.lua#L87-L115) 只根据 parent_run_id 或显式深度计算。[`tests/test_subagents.lua:3068–3091`](../../tests/test_subagents.lua#L3068-L3091) 直接提供 parent_run_id。建议由统一入口根据实际谱系推导并验证，覆盖普通派发、fan-out、Review、Plan。另据 [`subagents/native.lua:268–270,299–312,684–698`](../../lua/pide/subagents/native.lua#L268-L270)，skills 列表现在写入提示，未在启动参数中体现为硬限制。PRD 应标明可强制限制的范围。

**F11　PR 预览的授权未绑定当前提交。** [`prd.md:381–386,401–403`](../prd.md#L381-L386)。实测预览后在本地增加提交、再制造未提交修改。新的预检给出 dirty_tree，原弹窗确认仍各调用了一次模拟 push 和 gh create。[`pr/init.lua:116–117,149–171,258–268`](../../lua/pide/pr/init.lua#L116-L117) 重用早先的预检，[`pr/gh.lua:319–325`](../../lua/pide/pr/gh.lua#L319-L325) 按分支名推送。需在写入前核对项目、工作树、remote、目标分支、HEAD 和预览版本。变更后重新生成预览，旧授权不继续执行。没有向外部仓库写入。

#### P2　补充回归

**F12　显式 reset_all 可能写出空 Thread 表。** [`thread/init.lua:1921–1924`](../../lua/pide/thread/init.lua#L1921-L1924) 先清空内存，[`thread/store.lua:152–159,201–203`](../../lua/pide/thread/store.lua#L152-L159) 的旧关闭回调仍存在，[`workspace/init.lua:825–828`](../../lua/pide/workspace/init.lua#L825-L828) 关存储时触发。单独实测先手动恢复 1 条记录，执行 `pide.reset_all()` 后磁盘为 0 条。此路径与正常退出不同。[`background/store.lua:152–156`](../../lua/pide/background/store.lua#L152-L156) 已有类似的旧回调失效处理。

**F13　返工撤回没有同步 ReviewRun。** [`prd.md:253`](../prd.md#L253)。运行中派发 Follow-up 后撤回，队列为空，ReviewRun 仍保留刚才的 rework 目标及 finding 列表。[`review/fix_loop.lua:480–495`](../../lua/pide/review/fix_loop.lua#L480-L495) 只传正文与去重键，[`thread/queue.lua:357–376`](../../lua/pide/thread/queue.lua#L357-L376) 无对应回滚记录。显式指定 finding_ids 时 [`review/fix_loop.lua:152–178`](../../lua/pide/review/fix_loop.lua#L152-L178) 跳过打开状态过滤，已解决项仍可再次派发。区分历史派发记录与当前待处理状态，默认与显式筛选均核对可派发条件。

## 4. Phase 3 计划评估

**建议保留的约束**　只聚焦 Pi，暂缓 ACP、额外知识域和内置 Skills。继续通过组合根注入跨层查询。读状态默认单次，Watch 显式开启。Settled 可逆且不销毁工作树。高风险操作先预览并默认取消。把真实 Pi 和 GitHub 验收列入交付条件是正确的。

**建议调整的顺序**　可以并行准备交互、协议样本和测试。在相关前置用例通过后再开放对应用户入口。计划 [`phase3.md:394`](phase3.md#L394) 的三批并行需要细化到子任务。

| 次序 | 对应计划 | 开发前先明确 | 建议的放行测试 |
| --- | --- | --- | --- |
| 0 | 现有行为修复 | 恢复、工作区身份、退出、队列确认、投递与工具轮次、写入归属 | F1–F5 双进程和失败注入。F8–F11 在对应写操作开放前通过 |
| 1 | P3-2a → 2b/2c | 请求标识、异步响应、超时、后台焦点归还、主线程和子代理一致性 | 真实扩展同时请求两次，反序响应，等待超过 5 秒，超时或切换 Thread 后旧响应不得落到新请求 |
| 2 | P3-1b → 1c → 1a | 固定审查快照、需求来源和有效证据。先做能力与选择器，最后迁键 | A..B 与 HEAD=C，未提交快照生成后文件再变，错误行号，空工作区无 Thread，多 Thread 选择，复审复用原需求 |
| 3 | P3-3a/b/c | 队列重同步与 P3-2 共用取消/恢复处理，删除依赖稳定引用，Composer 使用同一发送构造逻辑 | 同文不同附件、消费与撤回同时发生、清空失败、重启、跨区祖先、已有草稿、过期引用 |
| 4 | P3-4a → 4d | 先提供只读 PR/CI 状态，再以已确认的状态驱动可逆 Settled | 切分支时旧查询晚到，重开 PR，当前有未提交或未保存内容，任务完成后重新评估，手动恢复不立即再次收起 |
| 5 | 拆分 4b/4c | 分开远端评论读取、CI 排查、同步 base、PR 编辑、Ready/Merge、删分支和媒体上传 | 分页、跨仓 PR、状态未知、确认后远端 SHA 变化、冲突、网络结果未知、撤销授权均有可解释结果。外链上传单独授权或延期 |

### 4.1 真实 Pi 协议先于弹窗

[`phase3.md:40–55,138–154,265–277,354–362,386`](phase3.md#L40-L55) 已发现控制器路由断层，但只考虑不同 Thread 并发。用本机 Pi 1.10.0、空配置、无模型的临时扩展，通过真实 `thread.send` 调用一个斜杠命令。扩展在同一个 Thread 同时发出 A 和 B 两个确认，超时分别为 6.25 和 6.30 秒。

- 约 0.52 秒收到两个 needs_input，只有 B 留在 pending_ui_request。约 5.62 秒返回 rpc timeout，状态为 failed。约 6.78 秒收到扩展完成通知，7.73 秒仍是 failed 且挂着 B。见 [`thread/ui_requests.lua:20–23`](../../lua/pide/thread/ui_requests.lua#L20-L23)、[`thread/runtime.lua:522–537`](../../lua/pide/thread/runtime.lua#L522-L537)、[`thread/init.lua:727–753`](../../lua/pide/thread/init.lua#L727-L753)。测试只验证扩展协议，未调用模型。
- 真实通知含 `notifyType=warning`、`statusKey/statusText`、`widgetKey/widgetLines/widgetPlacement`。现有 [`tests/mock_pi.py:798–810`](../../tests/mock_pi.py#L798-L810) 给这些通知提供统一的 title、message，不能验证字段适配。建议保存脱敏真实帧作为测试输入。
- 把 Thread、进程代次和 request ID 一起校验。将等待用户的时间与普通 RPC 超时分开。明确多请求排队或拒绝策略，超时、Stop、被新消息取代和进程退出都要终结对应请求。仅关闭浮窗可能留下仍在等待的扩展。
- “在屏幕上可见”与“用户当前正在操作”分开。另一分屏在 Insert 时避免自动移动焦点。`set_editor_text` 的强制覆盖选项与“不覆盖草稿”需统一，建议冲突时提供对比与采纳。

### 4.2 Reviewer 的两条轴要能重现

[`phase3.md:33–39,119–132`](phase3.md#L33-L39) 的 Standards-only 降级合理，前提是启动前清楚展示最终轴和来源。当前 [`review/reviewer.lua:871–898`](../../lua/pide/review/reviewer.lua#L871-L898) 无显式 Thread 时取第一条，无 Thread 则报错。从纯 Diff 启动要决定如何选择承载 Thread，并显示审查目标与返工目标。Workspace 初始 prompt 可能属于别的任务，有计划也不等于计划仍代表原需求。自动发现只能算候选，展示可核对的原文、来源和修订，允许修改或关闭 Spec。

[`review/run.lua:159–175`](../../lua/pide/review/run.lua#L159-L175) 存 requirement，[`review/fix_loop.lua:1081–1095`](../../lua/pide/review/fix_loop.lua#L1081-L1095) 的 requirement_text 依赖新调用传入。若只存摘要，复审可能不再使用首次审查的完整文本。建议记录可复现的需求快照或版本指针，复审默认沿用，切换基准时明确提示。另需避免把系统结果、工具指令、计划更新协议或上一轮问题包误当需求。

### 4.3 队列、删除和上下文引用

- [`phase3.md:56–63,160–176,358`](phase3.md#L56-L63) 引用现有 resync_client 就能串行对账的假设已被 F3 反例推翻。用户删除、撤回、改道应先定义远端是否已消费。普通评论、Reviewer 返工和 Plan Nudge 分别保存撤回所需信息。系统队列还应验证不重复投递，光检查本地长度不够。
- [`thread/runtime.lua:501–509`](../../lua/pide/thread/runtime.lua#L501-L509) 与 [`thread/queue.lua:431–442`](../../lua/pide/thread/queue.lua#L431-L442) 分别重建发送文本。Composer 引用需要一个共同的展开入口，明确引用采用选择时快照还是发送时现值，并显示截断、失效和所属 Workspace。重放同一项不应无提示换成新的诊断或文件内容。
- [`phase3.md:60–61,170`](phase3.md#L60-L61) 一处只提同区引用，另一处要求检查所有引用。跨工作区 Merge、未打开工作区、后台任务、评论和已存 ReviewRun 都可能继续引用旧 Thread。优先实现可恢复的隐藏及停止，若做物理删除，先明确怎样证明所有来源都不再依赖该 session。无法证明时保留文件。

### 4.4 远端状态、授权与工作区生命周期

- **状态身份。** [`phase3.md:183–188,290–300,357`](phase3.md#L183-L188) 以 ws_id 缓存和合并在途请求。工作树可以切分支、换远端、同分支重开 PR。在状态中带上仓库、PR 编号、分支与 head SHA，过期返回不得覆盖新状态，也不得触发 Settled。区分未知、无 PR、无检查、检查失败、尚未完成与已通过。让手动刷新绕过旧缓存。
- **授权和提交。** [`phase3.md:65–68,202–208`](phase3.md#L65-L68) 要明确哪些条件必须阻止，哪些可警告后确认，数据缺失时如何处理。提交前独立复核，不复用旧预检。合并时可用 [GitHub CLI 的 `--match-head-commit`](https://cli.github.com/manual/gh_pr_merge) 将操作绑定到已核对的远端提交。明确区分请求被受理、进入队列与已合并。删分支需要显示实际仓库和分支，PR 已关闭本身不足以证明该分支没有新工作。
- **远端评论。** [`phase3.md:69–71,193–196,387`](phase3.md#L69-L71) 需区分 Review Thread、Comment 和本地 C-ID。[GitHub 的 GraphQL 定义](https://docs.github.com/en/graphql/reference/pulls#pullrequestreviewthread) 将 isResolved 放在 Review Thread 上。按线程分页并保留回复关系、side、修订和过期锚点。[`comments/state.lua:363–380,547–565`](../../lua/pide/comments/state.lua#L363-L380) 的 sent + pending 没有追问草稿时不可勾选发送，且现有构造函数固定 origin 为 reviewer。要明确是追加追问后发送，还是另行发起返工。导入去重键与远端来源必须能跨重启保存，本地解决与远端同步分开确认。
- **Settled。** [`phase3.md:78–82`](phase3.md#L78-L82) 只在超期条件明确排除脏树，[`phase3.md:214,374`](phase3.md#L214) 则对所有自动进入路径要求干净。[`prd.md:114–118`](../prd.md#L114-L118) 的文件变化和终端活动比 [`phase3.md:215`](phase3.md#L215) 的监听清单更宽。建议测试“合并后恢复并开始新工作，仍收到旧 merged 快照”，以及“查询时忙、后来转闲”和“无 PR、无新事件但超期”。明确只读、未保存 buffer、未推送提交、活动任务和手动恢复的优先级。先保证标记可逆，保持与归档、清理分离。

## 5. 验证记录与交付判断

| 验证 | 已核对结果 |
| --- | --- |
| 测试环境 | Linux，Neovim 0.12.2，Git 2.52.0，提交 `99acfe3` 的独立临时副本 |
| `make check` | 139 个文件，luacheck 零警告零错误，StyLua 检查通过 |
| `make test` | 21/21 个测试入口通过，含架构 smoke 和 20 个 test 文件。转录性能用例中 5,202 行初载 500，200 个流式片段合并成 25 次尾部更新，流式期间零次全量渲染 |
| 针对性验证 | 独立 Neovim 进程重开、同名仓库反序、mock 多工具轮、队列拒绝、历史审查、错误证据、计划状态与自动提交、嵌套派发、模拟 PR 推送、Chrome 键盘操作及窗口缩放、本机 Pi 1.10.0 无模型扩展 |
| 未覆盖 | 真实模型内容和 OAuth、真实终端的增强键盘协议及焦点手感、Windows 和 macOS 实机、真实 GitHub 写入与远端合并 |

**交付判断**　先把会话重开、跨工作区隔离、评论回写和撤回做成一个可反复运行的回归流程。通过后再开放 Reviewer 和队列编辑。可并行准备只读 PR 状态，合并、删分支和上传应单独验收。保留当前静态架构检查，同时增加从真实用户入口开始的失败场景，避免再次出现底层函数已测试、实际入口却未接入的情况。

**评审汇总**　Standards 有 2 项规范对齐问题和 4 项架构判断，最重要的是生命周期和保存时机。Spec 按独立修复点归为 13 项，其中 2 项 P0、9 项 P1 和 2 项 P2，最严重的是历史覆盖和跨工作区误回滚。两组存在因果关联，不合并计数。
