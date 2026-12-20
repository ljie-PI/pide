# pide.nvim 重构与 Phase 3 执行计划

**从 T00 开始。** 先保护历史、投递和发布，再交付 Reviewer、Extension UI、队列与 Thread 管理、PR 生命周期和 Workspace Settled。每个任务对应一个 GitHub Issue。进度和技术前置以 GitHub 的状态和阻塞关系为准。`P3-1a` 等是原功能编号，`P3-02` 专指评审中的并发确认缺陷。

**基线**　实现 `22227d8`，产品与交互 `99acfe3`。覆盖 37 项评审问题，补充失效锁竞争 `LOCK-01` 和元数据覆盖 `META-01`。任务表保留来源编号，问题证据与验收条件见各任务及对应 Issue。代码定位相对 `lua/pide/`。同时查阅 [PRD](../prd.md)、[交互原型](../ui.html) 和 [项目约定](../../AGENTS.md)。

**本期范围**　Phase 3 的 13 个子任务沿用原编号。涉及下表的功能以本计划为准，不为取消或暂缓的能力预留配置、占位命令或验收项。

| 范围 | 本期交付 | 取消或暂缓 |
| --- | --- | --- |
| T07、T08 队列 | 只操作本次连接的活动队列。重启遗留消息可查看、复制后手动发送。展示 Pi 实际消费模式 | 不自动重放历史，不覆盖 Pi 模式设置 |
| T17 扩展请求 | 同一 Thread 按到达顺序逐项作答，保留请求身份和超时 | 不做多请求管理面板 |
| T20 Thread 删除 | 活跃任务先 Stop，确认停止后从列表删除，保留会话文件 | 取消强制删除和物理清理 session |
| T23、T24 PR | 单向导入评论，保留仓库内图片及手填链接 | 暂缓远端回贴、解决状态回传和媒体上传器 |
| T26 Settled | 手动 Park、重新激活、根据已核实的 PR 合并或关闭自动收起 Managed | 暂缓按空闲天数自动收起及终端活动推断 |

**边界**　只扩展现有 Pi 与 Git 工作区。保留用户的 Pi 扩展与 skills，不引入 ACP、多后端抽象、Spec Graph、内置 Skills 管理器、无 Git 的 Scratch 工作区或 `pi-subagents` 适配器。不以删除现有数据、重置用户配置、放宽架构测试来通过验收。

## 1. 如何接手

1. 从任务表选择未指派且无开放前置的 Issue。`ready-for-agent` 表示工单已具备交接信息，实际能否开工需核对 GitHub 的阻塞关系。以一个任务或其明确标出的子步骤作为一次交接。检查当前分支和未提交文件，复核对应源码和用例。已修复的问题以反例和通过的测试说明，避免重复改动。
2. 可复现的行为缺陷先写能在基线失败的最小回归，再修代码。新功能先确认输入、输出、拒绝条件和状态归属，再接界面。每个可合入改动同时交代码、测试、相关文档。纯结构整理用改动前后相同的行为测试，原型偏差单独验证。单个大任务可按正文顺序拆分，未完成的入口不得对用户显示为可用。
3. 表中只列**技术前置**。按编号顺序执行即可，独立任务也可并行。T00 后先做 T01 和 T02。T01 完成后可分别处理 T03、T04、T05。T04、T05 就绪即可接入 T08，不依赖 T06、T07。
   - **同批发布**　T01、T04、T05、T08 可分别开发验证，合为一个可发布的恢复版本。单独的写入保护不得作为要求用户手动恢复的过渡版本发布。
   - **共同合入条件**　T17–T27 开放 Phase 3 新入口前，T03、T07、T08 必须全部验收通过。把这条规则和表中前置一起用于排期及交接。T06 可提前交付协议修复。
4. 并行开发按域分工。修改同一门面、`lua/pide/init.lua`、`workspace/init.lua`、`workspace/lifecycle.lua`、`plugin/pide.lua`、`keys.lua`、`menus.lua`、`tests/mock_pi.py` 或 `doc/ui.html` 时由一名集成人按依赖顺序接线，后合入者重新验证已有调用方。先落被调用的实现，再在同一可用版本暴露命令和按键。
5. 交接记录写明任务号、基线与变更提交、已通过的前置、复现输入和实际结果、接口及数据格式变化、执行的命令和平台、尚未验证的路径、待决项与下一个可开始任务。不要把 mock 结果报告为真实服务结果。

| 任务 | 直接依赖 | 工作成果 | 评审或功能来源 | Issue |
| --- | --- | --- | --- | --- |
| T00 | — | [基线与可重复的故障样本](#t00-建立基线与故障样本) | 全部 | [#229](https://github.com/ljie-PI/pide/issues/229) |
| T01 | T00 | [工作区解析、关闭顺序、写入保护](#t01-明确写入对象和关闭顺序) | ARCH-13b、ARCH-16a、ARCH-01、META-01 | [#230](https://github.com/ljie-PI/pide/issues/230) |
| T02 | T00 | [拒绝清队列时立即停止重放](#t02-先阻止清空失败后的重复投递) | ARCH-05a | [#231](https://github.com/ljie-PI/pide/issues/231) |
| T03 | T01 | [预览与实际推送绑定](#t03-让-pr-创建只发布用户确认的内容) | ARCH-11 | [#232](https://github.com/ljie-PI/pide/issues/232) |
| T04 | T01 | [单写者与临时文件清理](#t04-保持单写者限定临时文件清理范围) | LOCK-01、ARCH-13a | [#233](https://github.com/ljie-PI/pide/issues/233) |
| T05 | T01 | [投递来源与本地队列编号](#t05-持久化来源与用户队列-id) | ARCH-02、ARCH-15b、ARCH-05b | [#234](https://github.com/ljie-PI/pide/issues/234) |
| T06 | T02 | [Pi 运行终态、命令回执与并发请求](#t06-分清运行终态命令回执与人工等待) | ARCH-04a、P3-02、P3-2a | [#235](https://github.com/ljie-PI/pide/issues/235) |
| T07 | T05、T06 | [统一队列变更与消费核对](#t07-一处核对所有用户队列变更) | ARCH-05a、REQ-02 | [#236](https://github.com/ljie-PI/pide/issues/236) |
| T08 | T04、T05 | [离线恢复与工作区状态](#t08-默认离线恢复完成-arch-01) | ARCH-01、ARCH-16c | [#237](https://github.com/ljie-PI/pide/issues/237) |
| T09 | T07、T08 | [评论投递、回复归档、草稿](#t09-评论只归档可归属的最终答复解决时保留追问) | ARCH-06、UX-07 | [#238](https://github.com/ljie-PI/pide/issues/238) |
| T10 | T08 | [派发目标、资源限制与表单](#t10-让子代理按实际父链目标和执行能力派发) | ARCH-12、REQ-03a、UX-03a、ARCH-15c | [#239](https://github.com/ljie-PI/pide/issues/239) |
| T11 | T07、T08 | [Plan 转换与安全提交](#t11-合并-plan-转换流程明确每次提交的归属) | ARCH-07a、ARCH-07b、ARCH-08、CHECK-01、ARCH-15c | [#240](https://github.com/ljie-PI/pide/issues/240) |
| T12 | T01 | [异步 Git 状态与纯渲染](#t12-git-状态异步更新重绘只读内存) | ARCH-03 | [#241](https://github.com/ljie-PI/pide/issues/241) |
| T13 | T08 | [工作区引导、窗口与导航](#t13-从首次进入到返回代码修复浮窗登记) | UX-01、UX-08、UX-09、ARCH-14、ARCH-15c | [#242](https://github.com/ljie-PI/pide/issues/242) |
| T14 | T10 | [审查范围与证据一致性](#t14-冻结审查范围先核验证据再生成正式问题) | ARCH-09a、ARCH-09b | [#243](https://github.com/ljie-PI/pide/issues/243) |
| T15 | T11、T14 | [审查恢复与返工撤回](#t15-恢复-reviewrun-并同步返工状态) | ARCH-10、ARCH-16b | [#244](https://github.com/ljie-PI/pide/issues/244) |
| T16 | T08 | [会话谱系和 Merge 目标校验](#t16-复用只读谱系与目标校验) | ARCH-15a、ARCH-15c | [#245](https://github.com/ljie-PI/pide/issues/245) |
| T17 | T06、T13 | [Extension UI 对话和通知](#t17-extension-ui-对话和非阻塞通知) | P3-2a、P3-2b、P3-2c、CHECK-02 | [#246](https://github.com/ljie-PI/pide/issues/246) |
| T18 | T09、T15、T17 | [Reviewer 需求、启动、复审与键表](#t18-reviewer-先确定审查内容再开放入口) | P3-1b、P3-1c、P3-1a、UX-02 | [#247](https://github.com/ljie-PI/pide/issues/247) |
| T19 | T09、T13、T15 | [队列管理](#t19-queue-shelf-删除清空改道) | P3-3a | [#248](https://github.com/ljie-PI/pide/issues/248) |
| T20 | T07、T16、T17 | [Thread 搜索、重命名、删除](#t20-thread-搜索重命名与删除) | P3-3b | [#249](https://github.com/ljie-PI/pide/issues/249) |
| T21 | T19 | [Composer 引用](#t21-composer-引用的采集预算与重放) | P3-3c | [#250](https://github.com/ljie-PI/pide/issues/250) |
| T22 | T12 | [PR/CI 异步查询、Watch、徽章](#t22-prci-查询与显式-watch) | P3-4a | [#251](https://github.com/ljie-PI/pide/issues/251) |
| T23 | T09、T10、T13、T22 | [PR 面板、行级评论与 CI 排障](#t23-pr-面板远端评论和-ci-排障) | P3-4b | [#252](https://github.com/ljie-PI/pide/issues/252) |
| T24 | T03、T17、T23 | [同步 Base、更新 PR 与图片引用](#t24-同步-base更新-pr-与图片引用) | P3-4b、P3-4c | [#253](https://github.com/ljie-PI/pide/issues/253) |
| T25 | T24 | [Ready、Merge、Reopen、删远端分支](#t25-独立核查后执行-pr-终态操作) | P3-4c | [#254](https://github.com/ljie-PI/pide/issues/254) |
| T26 | T22、T13 | [Settled 与再激活](#t26-可逆的-workspace-settled) | P3-4d | [#255](https://github.com/ljie-PI/pide/issues/255) |
| T27 | T18、T20、T21 | [原型与产品操作一致性](#t27-核对产品操作与原型) | UX-02、UX-03b、UX-05 | [#256](https://github.com/ljie-PI/pide/issues/256) |
| T28 | T25、T26、T27 | [跨域回归、真实环境验收与交接](#t28-集成验收与交接) | 全部 | [#257](https://github.com/ljie-PI/pide/issues/257) |

### 交接检查点

| 完成范围 | 可交接的结果 |
| --- | --- |
| T01、T04、T05、T08 | 旧记录可离线读取，重开不会覆盖索引或把历史消息交回 Pi。T08 在没有 T07 的版本上也要通过旁路测试 |
| T02、T06、T07 | 当前会话的清空、撤回和重同步以实际回执为准。与 T08 集成后复跑历史隔离用例 |
| T03、T07、T08 | 三个 P0 均有失败路径验证。按任务表开放已满足技术前置的新入口 |
| T17–T21 | 交互按各自依赖交付。Reviewer 与队列管理可分工，Thread 管理与 Composer 的公共门面由同一人集成 |
| T22 | PR 状态查询可供面板和 Settled 使用，后两者可以并行开发 |
| T25、T26、T27 | 进入 T28，按第 7 节核对代码、文档和未验证事项 |

原方案设计决定的落点为 D1 架构见第 2 节，D2–D3 键位与需求见 T18，D4–D5 请求与展示见 T06、T17，D6 队列见 T02、T07、T19，D7–D8 会话与引用见 T16、T20、T21，D9–D11 远端状态、评论、授权和图片引用见 T03、T22–T25，D12 工作区生命周期见 T26。

### 优先级和影响

按问题编号去重，共 39 项，P0 有 3 项、P1 有 18 项、P2 有 18 项。ARCH-15c 分四处实施。T08 的历史重放是 ARCH-01 与 ARCH-05a 的联合回归，T11 的依赖修正只影响排期，两者不重复计数。

- **P0**　现有入口可复现历史成批覆盖、指令在撤回后继续执行或重复执行、发布超出确认范围的提交。先防止危险动作，再验证完整恢复路径。包括 ARCH-01、ARCH-05a、ARCH-11。
- **P1**　核心流程受阻、任务执行目标或结果错误，或需特定条件才能触发的严重损害。相关能力开放前修。**P2**　局部误操作、有替代路径、原型偏差、实证重复或触发范围窄的缺陷。随使用该代码的任务修。
- 影响按单次后果区分。**严重**涉及历史丢失、跨目标写入或非预期执行，**高**涉及局部丢失、任务中断或主要结果错误，**中**影响工作效率或导致用户误判，**低**限于维护与内部状态。优先级还考虑触发前提和恢复成本。功能任务标明交付顺序和缺口影响，不把未开发功能算为线上缺陷。
- **分级调整**　ARCH-02 仍可能串改仓库，需显式恢复、旧 ID 碰撞且评论同号，列 P1，必须在自动恢复前完成。ARCH-13a 确可删除特定命名的产物，默认 Thread 编号不产生这种名称，已确定为 P2。LOCK-01 要求存在遗留锁并同时回收，受控时序可复现，列 P1。META-01 仅在已有元数据不可读或损坏时覆盖原文件，列 P1。其余沿用评审分级。同级先后由依赖决定。

## 2. 架构与共用契约

| 归属 | 负责的状态与操作 | 禁止的依赖或副作用 |
| --- | --- | --- |
| L0 `config/lifecycle/process/transport_pi/util` | 配置校验、进程、RPC 帧、通用资源释放 | 不认识 Thread、评论或窗口 |
| L1 `workspace → background → subagents → thread`（由低到高） | Workspace 管根目录、锁、存储、Git 状态与收起标记。Background 管进程。Subagents 管派发与自身请求。Thread 管会话、投递、Plan、主请求及受控运行的转接 | 低层不反向加载高层，Thread 不直接回写评论或 ReviewRun |
| L2 `ui → comments`（由低到高） | UI 管窗口、按键、选中和临时展示。Comments 管来源、草稿、对话、确认与回滚 | UI 不直接依赖 Comments、Review 或 PR。展示状态不作执行依据 |
| L3 `review`、`merge` | Review 管快照、证据与返工。Merge 管来源比较、目标与交接 | 两域不互引，均只经 `pide.thread` 查询谱系 |
| L4 `pr`、组合根与命令入口 | PR 管远端身份、缓存、Watch、授权和操作结果。组合根提供跨域回调，入口调用公共 API | PR 不依赖 L4 入口，入口涉及 PR 时只用 `pide.pr` |

跨域只走 `pide.<domain>`。域内子模块不能加载自己的 `init.lua`。例如 `thread/queue_ops.lua` 接收当前 Thread、客户端和必要回调，向调用方返回变更结果。`thread/init.lua` 负责接线并发布结果事件，Comments 与 Review 分别通过公开订阅处理结果。需要向低层提供高层数据时，由组合根注入查询或订阅，复用现有 `configure_actions`、`configure_workspace`、`configure_comments`。新增订阅随 reset 注销，重复 setup 不增加监听。

**数据格式**　各域管理已有文件的读写，新增可选字段同时补读写与缺省测试。缺失文件、损坏文件分开处理，遇到不能解释的版本保留原件并返回原因。沿用现有回滚记录和事件，新增稳定投递 ID 即可，不引入通用元数据总线或统一迁移框架。

基线超 1,500 行的两个文件是 `thread/init.lua`（1,932 行）和 `ui/subagent_create.lua`（1,826 行）。T06–T08、T11、T20 从前者提取请求、队列、恢复、计划和会话管理，T10 从后者提取任务构造和派发编排。沿用门面及原调用方式，逐次回归。避免把同一批逻辑搬进另一个巨型文件。T28 重新统计行数、依赖和重复实现。模块名为建议落点，已有合适实现优先复用。

**接线时防止新增环**　保持 `ui/tabline → ui/views → ui/buffers`。由 `ui/init.lua` 把状态读取函数传给 views 和 buffers，把可见性判断和刷新回调传给 Extension UI，禁止 views 和弹窗实现相互加载。`pr/panel` 调域内操作，操作结果经事件刷新面板。`workspace/settled` 接收已查询的状态，不主动查询 PR。T06、T07 的事件只描述事实，落盘或撤销失败要向所属域返回错误，不能依赖订阅器抛错中止已执行的写操作。

**工作区、投递和展示快照的核验依据**

- 工作区以实际项目与工作树定位。运行期 `ws.id` 仅用于本次进程查找。异步结果还需核对工作区实例，关闭重开后旧回调失效。
- 用户队列项有本地稳定 ID，每次投递另有可追踪记录。消费证据来自对应客户端的事件和回执。RPC 请求 ID、队列 ID、评论编号分别保留。
- 展示快照可以过期。执行前从目标工作树或远端重新核验对象，界面选中项、缓存和旧预检都不能授权写入。

## 3. 先保护历史、投递和发布

### T00 建立基线与故障样本

在仓库根记录 `git rev-parse HEAD`、`git status --short`、`nvim --version`、`pi --version`、`gh --version`。运行文末命令。测试入口是 `tests/smoke.lua` 加 `tests/test_*.lua`。按实际清单核对结果，不能用既有用例通过推断评审中的缺陷已修复。

- 使用 `tests/helpers.lua` 在临时目录建独立仓库、同名双仓和关联 worktree。子进程分别模拟并发打开与先后重开，保留操作前后 JSON、Git 树、索引和实际命令记录。禁止拿用户现有 `.pide/` 注入错误。
- 扩展已有 `tests/mock_pi.py` 的队列及对话分支。以 Pi 1.10.0 的 `rpc-commands.md`、`json.md`、`rpc-extension-ui.md` 和脱敏的无模型扩展帧作基准。样本至少能控制命令接受、拒绝、处理后丢回执、事件交错和延迟。对不同安装版本先核对协议。测试真实 Pi 时隔离配置，不能借用用户凭据发起模型调用。
- 沿用 `pr.set_gh_runner` 与 `pr.set_push_runner` 记录 cwd、argv、提交对象和调用次数。新增异步接口时提供可控完成顺序的测试替身。故障测试与对应修复一同合入，不提交持续失败的基线。

### T01 明确写入对象和关闭顺序

**ARCH-01 · P0 · 严重**　首次保存按内存全量重建 `threads.json` 和 `comments.json`。正常重开后即使独占了写锁，未读历史的空内存也会覆盖旧索引，评论从 `C-1` 重新开始。JSONL 留存不能还原草稿、评论和关联。复现与修复见 [#230](https://github.com/ljie-PI/pide/issues/230)，代码见 `workspace/storage.lua:120`、`thread/store.lua:172`、`comments/state.lua:293`。本步先保护文件，T08 才默认开放自动恢复。

**ARCH-13b · P1 · 严重**　`thread/init.lua:365` 将显式未知 ID 回退为当前区，已能在错误目录创建 Thread。`background/supervisor.lua:397` 和 `pr/init.lua:104,238` 有同形逻辑，后两处还有其他预检，未证实真实跨仓发布。**ARCH-16a · P1 · 严重**　显式 `reset_all()` 先清空 Thread，后触发已注册的关闭保存钩子，能把两条历史写成空数组。普通退出需独立验证。

**META-01 · P1 · 高**　临时仓库中，`.pide/artifacts/workspace.json` 已无法解码，`workspace.rename` 仍返回成功并用新 JSON 覆盖原文件。`workspace/lifecycle.lua:36–52` 的 `persist_meta` 丢弃读取错误并回退为空表。重命名、归档、恢复以及 T26 的状态保存共用这条路径。损坏文件中尚可人工恢复的字段会丢失。

1. 在 `pide.workspace` 提供统一解析入口。只有未传 ID 才用当前区。明确检查实例、规范化根目录、closed 和操作需要的可写性。修改 Thread、后台、评论、PR 及菜单延迟回调的同形分支。解析失败在创建记录、启动进程、执行 Git 前返回可识别错误。
2. 每份索引区分未加载、有效空、有效非空和读取失败。仅确认文件不存在才取空默认。未加载、解码失败、不支持的版本、重复主键或不完整记录均不得按空集合写回。覆盖普通保存、延迟回调与关闭。此保护和 T08 离线加载同批发布，不要求用户调用会启动 Pi 的显式恢复函数。
3. 修正 `workspace/storage.lua:120` 对「不存在」和「不可读」的判断。`persist_meta` 及打开时的元数据读取保留读错原因，结构无效时阻止对应写入。合法旧文件只合并本次变动，保留未知字段。失败时恢复原内存值，不发成功事件。
4. 同步写失败保留原内容和未保存状态，异步失败通知所属工作区。重置先停新操作，在内存有效时完成待写，再取消定时器、使旧钩子失效、清内存、关闭存储和释放锁。沿用组合根逆序 reset 与既有 `on_before_close`，不假定每次启动的 `VimLeavePre` 注册次序相同。退出与显式 reset 分开验证。

**验收**　未知、关闭、只读、有效其他区、未传 ID 分开验证。目标失效时当前区新增记录和 runner 调用均为零。对截断 JSON、不可读文件和无效根结构执行重命名与归档，核对返回错误、原名称、归档标志及原始字节。缺失文件可初始化。两次 reset、重开后旧定时器到达、带待保存草稿正常 `:qa` 退出均核对磁盘。覆盖 `test_workspace.lua`、`test_thread.lua`、`test_comments.lua`、`test_background.lua`、`test_pr.lua`。

### T02 先阻止清空失败后的重复投递

**ARCH-05a · P0 · 严重**　运行中排入 A、B，mock 明确拒绝 `clear_queue` 后撤回 A，界面报告成功，实际执行 A、B、B。`thread/init.lua:772` 先删本地项，`thread/queue.lua:406` 忽略远端结果继续重放。Stop、Compact、Interrupt 和等待输入恢复也有清空或重放路径。详见 [#231](https://github.com/ljie-PI/pide/issues/231)。

1. 只修现有清空失败路径。检查 `clear_queue` 的返回值，清空被拒绝、超时或断连时停止重放，保留本地原项、附件、草稿与评论。明确拒绝报告失败，丢回执提示结果未知，不自动重试。不可先向用户报告撤回成功。
2. 仍允许中止当前执行，单独报告排队消息未确认撤回，不回填成可重发草稿。旧状态不明时不继续 Compact 或发送 Interrupt 的新指令。完整的入队、消费和重同步核对集中在 T07，T02 不另建状态机。

**验收**　`test_thread.lua` 对 A、B 分别注入明确拒绝与处理后丢回执。检查远端实际收到的命令、执行次数、仍在队列的项目及本地原文。拒绝时无额外 B，未知时不自动发送。不能只检查 API 返回值。T06、T07 变更异步路径时必须保留这组断言。

### T03 让 PR 创建只发布用户确认的内容

**ARCH-11 · P0 · 严重**　`pr/init.lua:116,258` 复用预览预检，`pr/gh.lua:319` 推送时重新解释分支名。预览后增加提交且制造脏树，新预检已失败，旧确认仍触发模拟推送和创建。影响预览到提交期间发生变化的工作树、远端与分支。详见 [#232](https://github.com/ljie-PI/pide/issues/232)。

1. 在 `pr/preflight.lua` 形成可比较的确认内容，含项目、工作树实例、实际 push URL 与目标仓库、源和目标 ref、Base 与 Head SHA、最终标题、正文及 Draft。`pr/preview.lua` 在编辑后刷新摘要。取消、切区或版本变化后旧确认失效。
2. `:PidePrCreate` 的确认路径与直接调用 `pr.submit` 都要核对授权并重新预检，不接受传入旧结果跳过检查。失配留稿、返回差异并要求重新预览。将推送源固定为已确认的 SHA，目标为完整远端分支引用，保留非快进保护。使用已核对的实际目标，避免 remote 名被改写。推送后、创建前重查远端 Head。
3. 区分推送失败、已推送但创建失败、请求结果未知及成功。创建结果核对仓库、分支和实际 SHA。接口不能原子绑定的部分明确告知，未知时先查现有 PR，不能盲目重试。提取同域的目标比较与授权检查供 T24、T25 使用。

**验收**　`test_pr.lua` 在预览后、确认后到 push 前、push 后到 create 前注入改提交、换远端、切分支、编辑及网络超时。断言实际 refspec 和目标、被阻止的下一步调用数为零、原草稿可取回。无真实远端写操作。

### T04 保持单写者，限定临时文件清理范围

**LOCK-01 · P1 · 严重**　同一工作树共享 `.pide/threads.json`。正常情况下 `workspace/lock.lua:138` 排他创建锁，另一个进程只读。失效锁存在时，两个进程都可能先判旧锁失效。A 停在 `workspace/lock.lua:164–168` 删除前，B 回收并重建锁，A 再按路径删除就会删掉 B 的新锁。受控交错下两个进程均可写，后写的完整 JSON 覆盖先写者。`workspace/fs.lua:81` 的原子替换只保护单次文件写入。

1. 保留单写者方案。按 D-A 选定回收方式。若自动回收，失效判定与删除必须由所有竞争者遵守的互斥机制保护，并在获得互斥后重读当前锁。单独增加一次 nonce 检查仍有检查到删除之间的窗口。无法可靠互斥时保留锁并只读打开，给出锁拥有者和处理说明。不得把未知或其他主机上的进程判死。
2. 在 `tests/test_workspace.lua` 用两个子进程和同步点复现上述顺序，分别覆盖正常持锁、失效锁、正在写入的锁、释放与竞争重开。每个时刻最多一个可写实例，失败者的写入被拒绝，释放旧句柄不能移除新锁。Linux 和 Windows CI 均使用可控的同步点，避免靠随机等待或仅 POSIX 支持的信号。

**ARCH-13a · P2 · 特定文件丢失，后果严重**　`workspace/storage.lua:16–35,299` 递归删除 `.pide/` 下任意含 `.tmp.` 或以 `.tmp` 结尾的文件。`load.tmp.report.md` 和显式指定 Thread ID `cache.tmp` 生成的正式 `plans/cache.tmp.md` 均会消失。默认 ID 不触发。实际原子写文件形如 `threads.json.tmp.<pid>-<高精度时间>-<序号>`。

只清理可确认归属的、已失活的暂存文件。优先限定存储目标和完整后缀，核对 `thread/fork.lua` 的独立写入点。任意附件和旧式不确定文件保留，不递归通配用户产物。调整原先期待删除任意近似文件的测试。

**验收**　除上述双进程验证外，在同一目录并置已知暂存残留、近似文件名和正式产物。通过 `thread.create({ id = "cache.tmp" })`、`thread.set_plan` 和 `thread.sync_plan_doc` 生成真实 Plan。重复可写打开只移除已知残留，只读、符号链接、正式 Plan 和报告内容不变。

### T05 持久化来源与用户队列 ID

**ARCH-02 · P1 · 严重**　两个同名仓库的文件独立，`workspace/init.lua:45` 却按种类、名称和进程内序号分配 ID。反序重开后，A 的旧 ID 被 B 复用。`thread/store.lua:46,71` 只更新 Thread 顶层，`comments/protocol.lua:36` 仍按投递里的旧值撤回。两边都有 `C-1` 时可使 A 保持 sent、B 已答评论变成 draft。详见 [#234](https://github.com/ljie-PI/pide/issues/234)。

**ARCH-15b · P2 · 中**　`comments/dispatch.lua:138` 与 `comments/subagent.lua:336` 重复生成回滚对象，修改一处会留下另一条旧路径。**ARCH-05b · P1 · 高**　`thread/queue.lua:9,236` 进程重启后从初值分配，恢复的 `q1` 与新项重号时按 ID 撤回会删错对象。

1. 通过 Workspace 门面用规范化的项目位置和工作树根解析持久来源，迁移边界见 D-B。区分实例句柄、所属工作树和跨区目标。在 Comments 内共用来源解析与投递快照构造，保存来源、评论 ID、首发或追问、原文、原确认、原目标及原审查关联。两条投递路径各自执行发送。按来源和评论 ID 联合查找、去重、回复、撤回。若一个提示中出现同号标签且无法区分来源，按来源分批。
2. 恢复时检查队列、历史投递、目标、返工记录中的嵌套引用。旧记录只有能证明同区才重新绑定。旧版 `threads.json` 和 v1 `comments.json` 的读取、规范化和序列化要成对测试。不得在打开时重写旧文件，不能识别的新版结构禁止降级覆盖。来源未打开或仅有旧显示名时保留待核对记录，禁止猜测。Thread 保存和传递引用，来源真实性由 Workspace 和所属业务域核验，Thread 不加载 Comments。
3. 分配本地 ID 时避开该 Thread 两个用户通道和历史未完成记录已用的编号。已有重号无法区分时不按 ID 修改。T08 读取旧编号只用于保留来源和避免冲突，不将旧项装回活动队列。系统队列继续独立编号、去重并记录送达。

**验收**　`test_comments.lua`、`test_comments_fanout.lua`、`test_thread.lua` 用反序双仓、改名、跨区、旧格式和未打开来源检查两份磁盘文件。首发与追问分别在本次连接撤回。重启后按旧 ID 撤回必须拒绝，两边的评论记录均不写。连续两次重启交替新增 Steer 和 Follow-up，按 ID 撤回本次新增项，只影响该项，旧记录保持原文与关联。

### T06 分清运行终态、命令回执与人工等待

**ARCH-04a · P1 · 高**　`thread/runtime.lua:281,359,651` 与 `subagents/native.lua:548` 在单次错误或 `agent_end` 提前收尾。若 Pi 随后重试、压缩、消费下一条消息，主 Thread 可能先变空闲，临时请求截断结果，子代理提前释放预算或发出交接。协议对照可确认时序缺口，实际发生频率未知。

**P3-02 · P1 · 高，落实 P3-2a**　`thread/ui_requests.lua:20` 与 `subagents/native.lua:473` 各有单个待答槽。Pi 1.10.0 同一扩展连续请求 A、B，只保留 B。`thread/runtime.lua:522` 同步等待 prompt 回执，超过约五秒即失败。`thread/adopt.lua:161` 只接一条响应路由。弹窗本身无法修复这三个问题。详见 [#235](https://github.com/ljie-PI/pide/issues/235)。

1. 扩展 T00 的真实帧样本。传输层保留发送、订阅和回复格式校验。主 Thread、临时请求和子代理按同一事件语义消费，业务状态分别持有。若需要共享纯事件判定，放入现有 L0 `transport_pi`，避免 Subagents 反向引入 Thread。
2. `prompt` 改走现有异步请求能力。区分受理、等待人工、执行和结束。`disposition=handled` 表示本次命令已由扩展处理，允许没有模型事件。`queued` 只表示接受排队。`started` 后以实际运行事件跟踪。`turn_end` 记录工具与计量，`agent_end` 观察单次结果，处理 `willRetry`、`auto_retry_start/end`、`compaction_start/end` 与 `queue_update`。运行到 `agent_settled` 后结合 `aborted` 和最终错误只结算一次。断连和显式停止走独立路径。旧客户端、旧请求的迟到事件不得结束新操作。
3. 保留 `thread.send` 调用方式，区分已提交、已接受和完成。沿用现有事件与返回表，必要时附稳定投递 ID。同步检查 `comments/dispatch.lua`、`review/fix_loop.lua`、`ui/selection_ask.lua`、`ui/thread_actions.lua`、`merge/handoff.lua:1169`、`menus.lua:436` 和 Thread 内部 Interrupt、Plan Nudge。交接入口不能在未确认时标为已启动，菜单发送被拒绝时要显示原因。RPC 传输超时不包含人工等待。兼容边界见 D-C。
4. 以客户端实例、Thread 或 run、请求 ID 保存有序待答集合。主请求归 Thread，受控子代理归 Subagents。`thread/adopt.lua` 的 `build_controller` 同时登记 `respond_ui` 与 `extension_ui_response`，都走同一响应函数。`thread.extension_ui_response(thread_id, reply, request_key?)` 与 `respond_ui` 共用校验、路由和队列恢复。身份独立于 `reply`，旧两参数调用仅在目标唯一时自动选取。原 `th.pending_ui_request` 与门面 `thread.pending_ui_request(thread_id)` 只展示首个有效请求。每次按此请求标识响应，随后显示下一项。受控路径从 `thread/run_binding.lua` 到 `subagents.respond_ui`、`subagents/native.lua` 全程透传请求标识。复用 `run_binding.gate` 的 opts 传入目标标识，出站前按请求类型及 `transport_pi.validate_ui_reply` 校验。发 `needs_input`、`ui_request_resolved`、`extension_ui_notification` 时带关联标识。
5. 回复前核对身份、时效和方法，单向帧发送成功只移除该请求。发送失败留可核查状态，其余请求继续等待。最后一项完成才按当前运行恢复。T07 合入前对无投递依据的消息不主动重挂，合入后仅对本次连接的活动队列执行核对。新消息覆盖、停止、压缩、打断时先处理相应 Pi 请求的取消或终止，不能只关窗口。超时、退出、重启清掉失效请求。未知结果不重复答复。

**验收**　`test_agent.lua`、`test_thread.lua`、`test_subagents.lua` 覆盖重试成功与耗尽、压缩后继续、扩展直接处理、进程退出和正常多轮，核对预算、结果与交接各结算一次。连续请求 A、B，等待超过五秒，回答 A 后仍可答 B。再让 A 到期，迟交 A 不能答到 B。主控与受控两种 API 都核对真实帧的 ID、载荷与次数。`test_merge.lua` 和菜单入口模拟迟到拒绝，不误报成功。

### T07 一处核对所有用户队列变更

**ARCH-05a · P0 · 严重，完成 T02**　当前 `resync_client` 不能保证保留项只重放一次。Pi 的 `clear_queue` 返回两通道移除的文本，`queue_update` 提供队列快照，`get_state` 的数量无法证明具体附件或投递身份。**REQ-02 · P2 · 中**　[PRD §5.2](../prd.md#L133) 约定 Steer 默认合并，空配置 Pi 1.10.0 实测两个通道均逐条，宿主未设置模式。连续补充指令可能分轮生效。

1. `thread/queue.lua` 保留本地数据转换。提取 `thread/queue_ops.lua`，按客户端串行处理初次发送、消费通知、撤回、排空、重挂和终止。记录原项、通道、原顺序、发送快照、引用、附件、关联投递和当前阶段。调用时把行号先解析成稳定 ID，再在应用变更前复核。重入时禁止对同一旧快照二次修改。
2. 先核对命令回执和期间的消费事件，再按下表提交结果。`clear_queue` 读取 `data.steering`、`data.followUp`，核对期间的 `queue_update` 以及输入处理器结果。已知无法消歧时在发出清空命令前阻止该次选择性修改。重放只包含确实被移除且应保留的项，维持各通道顺序，逐项检查接受、处理或拒绝。无法区分的同文异图、扩展改写和崩溃窗口不能靠文本或数量推断。保留结果未知的记录和原因。本任务只处理当前客户端的投递。无论 T07、T08 谁先完成，重启或切换客户端都不能把旧投递挂入新连接。

| 证据 | 必须得到的结果 |
| --- | --- |
| 入队被拒或输入处理器直接处理 | 拒绝保留可编辑原文。已处理项不伪装成待消费，不重新投递 |
| 明确拒绝清空 | 保留原状态并报告失败，不重复投递保留项 |
| 清空成功且目标确已移除 | 提交目标变更，仅重挂其余已移除项，按确认结果更新关联 |
| 消费发生在撤回前 | 展示已消费，不回填或撤销其评论。其余被清除项独立核对 |
| 部分重放失败、超时或身份有歧义 | 区分已确认、明确失败和未知项。仅保留可证实结果，不整批再发 |

3. 统一发送内容构造，区分用户输入、Plan 快照和系统折叠内容。用户操作不删除 `queue.system`。系统结果的送达标记只按实际消费推进。为评论、Review 返工和 Plan Nudge 传递投递结果，回填 Composer 与回滚业务状态分别控制。若写盘或订阅处理失败，留下待核对记录，不能宣称多文件原子成功。
4. 读取 Pi 会话实际 `steeringMode` 与 `followUpMode`，队列展示实际策略，读不到时显示未知。更新 [PRD §5.2](../prd.md#L133) 中默认合并的承诺。不主动设置模式，不新增插件配置。逐条和合并两种模式都要验证消费结果。

**验收**　`test_thread.lua` 对 Steer、Follow-up、Stop、Compact、Interrupt、等待输入后继续、入队拒绝、消费交错和重连跑矩阵。成功撤回 A 后远端只执行一次 B。对照远端执行顺序、原附件与引用、系统结果实际出现次数、磁盘和界面。T09、T15、T19 逐项补齐业务断言。

### T08 默认离线恢复，完成 ARCH-01

**P0 · 严重**　`workspace/init.lua:154` 在登记后发出打开事件，Thread 与 Comments 没有就绪保证。直接挂现有 `thread.restore_workspace` 会经 `reconcile` 启动 Pi 并在结束后写回，打开历史即可产生进程和写入。**ARCH-16c · P2 · 中**　`thread/init.lua:275` 首次创建 Thread 后才注册全局 provider，A 的首次创建会让 B 的历史数从 1 变 0，可能误导自动收起。

1. 在 `thread/restore.lua` 提取无副作用的读取与装载。工作区登记后、允许修改前，组合根组织既有恢复入口。核对 `background/supervisor.lua:148`、`subagents/init.lua:251`、`review/init.lua:183` 的打开订阅，清除与初始化重复的恢复调用，尤其是 `thread/init.lua:1067` 的嵌套恢复。保留关闭钩子。按工作区实例只加载一次，显式 `restore_workspace` 与自动打开共用实现。未调用 `pide.setup()` 时，显式离线恢复仍可用，未加载前遵守 T01 写保护。
2. 各域先校验版本、主键、计数器和必要结构，再发布结果。结构损坏时阻止相应写入，旧来源不明时保留记录待核对。传递实际加载结果，不依赖 `util.emit` 中会被捕获的异常。只读只展示。优先读取已有消息或本地历史，缺失标待核对。仅在用户发起新交互时连接 Pi。重启不恢复失效的待答请求。
3. 组合根在 setup 时按工作区注入 Thread 状态查询。区分未加载、加载失败、已加载为空和历史快照，分列运行、待输入和未读。活动查询失败不能当作没有活动。明确 `workspace.status` 的历史来源与 `get_status` 的 Git 状态用途。

**历史队列隔离 · P0**　基线显式恢复一条未完成 Follow-up 后，直接调用 `thread.stop()` 可清空旧项并回填草稿。另一次恢复后发送新消息，在运行期间更新 Plan，mock Pi 依次收到了新 `prompt`、`clear_queue` 和旧 `follow_up`。`thread/init.lua:1246–1249` 会从 `commit_plan` 触发重同步，`thread/queue.lua:420–449` 遍历了恢复进来的旧项。

- 在 Thread 的读取、保存边界将旧 `steering` 和 `follow_up` 转为只读的未完成记录，保留原文、来源、附件引用、关联与先后顺序。已有历史与本次遗留项合并一次，后续保存不得丢失或重复追加。新连接的两个用户通道从空开始。`queue.system` 仍走独立送达规则，不混入用户历史。
- 活动操作只读取当前通道。历史可查看、复制，用户主动编辑并发送时分配新投递 ID，不继承旧的撤回权限、已消费标志或自动触发评论与返工。旧项不自动写回草稿。按旧 ID 操作返回可识别原因。保护放在 Thread 和队列公共路径，不能仅禁用 Shelf 按钮。这条规则在 T07 合入后仍成立。

**验收**　用两个独立 Neovim 进程，先在仅有 T04、T05 及其前置的版本验证 T08，再与 T07 集成复跑。测试经公共门面，检查 mock Pi 收到的实际帧、磁盘与界面。

| 操作 | 必须观察到的结果 |
| --- | --- |
| 第一次保存两条 Thread、评论和草稿，再经 `setup → workspace.open_default` 重开 | 无需人工恢复，启动 Pi 次数为零。追加后重启，原内容和编号保留。A 首建不改变 B 的状态 |
| 恢复含旧 Steer、Follow-up 的 Thread，分别直接调用 `thread.send`、评论立即或排队投递、Review 返工 | 新请求正常处理或给出明确原因。旧消息不挂载、不清空、不重放，关联评论和返工未被误回滚 |
| 恢复后分别调用 Stop、Compact、Interrupt、响应恢复及按旧 ID 撤回 | 不自动回填旧内容，不向新客户端发送旧项，不清空历史。无活动请求时返回可识别的结果 |
| 恢复后发送新消息，运行中调用 `set_plan` 或 `apply_plan_patch` | 仅有历史项时不发 `clear_queue`。确有本次新排队项时只核对新项。两种情况均无历史文本重发 |
| 重复打开、无 setup 显式恢复、添加新空 Thread 并发送、再次保存重启 | 每个域只加载一次，历史数量不膨胀。恢复后的原 Thread 和新 Thread 均能正常接受新消息 |

## 4. 修复核心流程，整理相应模块

### T09 评论只归档可归属的最终答复，解决时保留追问

**ARCH-06 · P1 · 高**　`thread/runtime.lua:190` 在每个 `turn_end` 清投递关联，工具进度如 Checking app.lua 可能被保存为答案。`comments/dispatch.lua:163–196` 的立即发送只发通知而未同步处理状态，用户能在答复前解决。影响多轮及立即投递批次。**UX-07 · P1 · 高**　`comments/state.lua:794` 与 `doc/ui.html` 的解决动作清空已保存追问，重开无法取回。

- 首发、追问、立即和排队共用投递状态转换。按 T05 来源和 T07 投递 ID 记录评论集合、消费、所属轮次及已归档消息。先改状态再发界面事件。未消费或处理中不能解决，撤回只逆转本次修改。
- 保留工具进度在 Thread。对能归属到批次的最终答复按 `[C-<id>]` 分段，一项只追加一次。完全无标签且确定所属批次时按 [PRD §6.6](../prd.md#L227) 给每项追加短摘要和 Thread 链接。部分回答仅归档已匹配项，重复标签、插话、终止或来源不明时保留待核对信息。不能凭整个会话结束自动解决。
- 已保存的追问在解决时保留并取消勾选，解决期间不可投递，重开后可继续编辑。Dock、浮窗、原型和磁盘读回一致。无需为普通解决操作增加确认框。

**验收**　`test_comments.lua`、`test_comment_dock.lua`、`test_comments_fanout.lua` 比对立即与排队各经两轮工具、交错批次、无标签与部分标签、取消。原型 C-2 与真实工作区走保存追问、解决、重开、重启，历史原文不变且解决期间不可投递。

### T10 让子代理按实际父链、目标和执行能力派发

| 缺陷与影响 | 原因及修改 |
| --- | --- |
| ARCH-12 · P1 · 高。`max_depth=1` 下从子 Thread 再开表单仍能运行，深度仍是 1，可能超出进程和费用限制 | `ui/subagent_create.lua:1378` 传父 Thread，`subagents/limits.lua:87` 依赖显式父运行。派发域先由已登记的 child Thread 反查父 run，核对显式参数、深度、并发、预算与恢复记录。归属有矛盾时返回原因。检查通过后才创建树、占额度、启动进程，失败释放已占资源 |
| REQ-03a · P1 · 高。指定执行树 B，仅在源 A 添加无关笔记就切回 A | `subagents/workspace_select.lua:153,352,500` 把全仓脏状态当成任务依赖。按项目、路径和版本绑定 B，无关文件不打扰用户。确实缺少输入时，Subagents 返回冲突原因、涉及文件和 A/B 路径。UI 展示能执行的选择，如继续用 B、明确共享 A 或取消。没有交互界面时返回原因，不换目录 |
| UX-03a · P2 · 中。内置端仅支持 fresh，表单却能提交必失败的 fork、compact | `ui/subagent_create.lua` 仅管输入和反馈。Subagents 管任务包构造、能力及执行校验。需要启动并绑定子 Thread 的单项、批量操作由 Thread 调用 `subagents.spawn/spawn_fanout` 并复用 `adopt_run`。预填、选择、循环和提交共用 `subagents.capabilities` 的 `optional.context_modes`，回退执行端后保留输入并重验。独立 Thread Fork 不受影响 |
| ARCH-15c 路径部分 · P2 · 低 | `comments/subagent.lua:101` 与 `subagents/workspace_select.lua:138` 的 Git 状态解析交给 Workspace 的只读接口。共用重命名、空格和分隔符处理，所选评论文件与任务依赖仍分别筛选 |

**验收**　`test_subagents.lua` 与 `test_comments_fanout.lua` 走真实表单、批量、恢复后嵌套、伪造参数、Reviewer 和 Plan 委派。越限时无新树和进程。比较无关笔记、未保存目标、必需的未跟踪附件和带空格重命名，核对实际 cwd。切换执行端后不支持的模式无法提交。

### T11 合并 Plan 转换流程，明确每次提交的归属

**ARCH-07a · P1 · 高**　`thread/init.lua:1183,1301,1326,1361,1386` 分散处理设置、补丁、单步和重开。补丁能改变步骤但漏建基线。一次结束 A 并启动 B 还可能把 A 的改动算给 B。已批准步骤重开可能复用旧修订。**ARCH-08 · P1 · 高**　`thread/step_commit.lua:271,623,975` 工具结束后只对内容核对不足，外部 `chmod +x` 可随工具修改被提交。

**前置 T07、T08**　`thread/init.lua:1246–1249` 的 `commit_plan` 会触发队列重同步。Plan 更新只能经 T07 核对当前连接的排队消息，不能读取 T08 的历史项。Plan 更新与队列同步分别报告结果。重同步失败不重复执行已完成的 Plan 转换或 Git 提交。

1. 新建域内 `thread/plan_transition.lua` 或等价模块，统一输入旧计划、候选计划、预期修订、调用来源和提交权限。`set_plan`、`apply_plan_patch`、`record_plan_step`、`reopen_plan_step`、UI 和委派共用转换校验。补丁只描述事实，执行 Git 仍须符合原授权与配置。重复补丁不重复写报告、发事件或提交。
2. 先结束旧步骤并记录提交、拒绝、失败或跳过，归属未清时标为待处理，再从确定的仓库状态建立下一步基线。批准后重开产生新修订并重新审批，历史报告和 SHA 只属于旧修订。提交与保存分步失败时先核对已存在的提交，禁止盲重试。
3. 基线、工具结束、构造临时索引和生成提交前比较存在性、内容、文件类型、链接目标、Git 模式、原索引和重命名两端。使用已验证的对象构造候选树，核对 `core.fileMode`。归属不明时跳过并报告路径，不改变用户的暂存或工作文件。
4. **ARCH-07b · P2 · 中**　活跃基线仅在内存。重启见 `in_progress` 但缺原证据时立即标明要人工核对。禁止从当下工作树反推旧起点，明确新的修订如何重新开始。**CHECK-01 · P2 · 中**　无关文件仅 `:edit!` 或撤销也触发 `user_edit`。将 `changedtick` 作为复核信号，按 D-D 决定是否放宽。**ARCH-15c 编号部分 · P2 · 低**　由 Thread 的 Plan 接口统一扫描正式和 loose 项，分配首个可用 ID，替代 `thread/plan_patch.lua` 与 `ui/plan_view.lua` 双份实现。

**验收**　`test_plans.lua` 统一比较四条入口的报告、修订、事件和 Git 树。覆盖 A 完成同时 B 开始、编号空洞、批准后重开、提交失败、重启切分支。正例为仅工具改 app.lua，反例为权限变化、替换链接、额外暂存、目标被改。无关文件重载、修改后撤销和带未保存修改分组，检查工作目录和索引。平台不记录模式时标明跳过范围。重开含旧队列的 Thread，在新消息执行期间分别设置和补丁更新 Plan。复用 T08 的帧断言，另测本次有排队项且 Pi 拒绝清空的情况。

### T12 Git 状态异步更新，重绘只读内存

**ARCH-03 · P1 · 中**　`ui/tabline.lua:681` 经 `workspace.get_status` 同步等待 Git。小仓库 10 次重绘启动 50 个进程，数量随仓库而异。所有已绑定工作区都可能遇到输入卡顿，增加 PR 徽章会扩大调用次数。

在 Workspace 域内按实例缓存分支、基准、ahead/behind、脏状态、采样时间和错误，可提取到 `workspace/git_cache.lua`。保留需要即时结果的显式查询，另提供纯缓存读取。打开、切换、保存、重新获焦、工具写入及 Git 操作后异步刷新，合并在途请求，事件集中到达时补一次最新查询。核对实例、根目录、分支和刷新代次，旧回调不能覆盖新状态。冷启动显示未知，失败保留旧值并标过期。状态变化才请求重绘，关闭或 reset 清理进程和订阅。

**验收**　`test_workspace.lua`、`test_thread_view.lua` 拦截进程创建，冷、热各连续调用 `ui._render_tabline()` 十次，渲染栈内进程数均为零。模拟慢返回、无上游、换分支和关闭后回调，确认 UI 仍响应。

### T13 从首次进入到返回代码，修复浮窗登记

- **UX-01 · P1 · 中**　仅 setup 后 `<leader>aa` 无反馈，`keys.lua:25` 吞掉 `ui.open_thread` 的无工作区错误。在 L4 的 `keys.lua` 和命令入口处理该错误，保留程序调用 `ui.open_thread()` 返回 `nil, "no active workspace"` 的契约。未绑定时说明 Default 在原目录、Managed 新建独立树、External 挂载已有树，按当前路径提供有效选择。确认后走 T08，优先打开已有 Thread，空且可写才新建。取消保留当前窗口和磁盘，非 Git、只读、加载失败显示可行动原因。
- **UX-08、UX-09 · P2 · 中**　`ui/thread_actions.lua:111` 把搜索下一处的 `n` 映射为新建。移到已有 `.` 菜单，保留 `n/N`。`ui/views.lua:431` 固定窗口使 `:b#` 等返回 E1513。保留固定窗口和原生导航，在 Thread 菜单和帮助中展示同区 `:PideTabPrev`、`:PideTabNext`、`:PideTab 1`，说明 Tab 只切 Thread。
- **ARCH-14 · P2 · 低**　`ui/floats.lua:53` 使用 `#list` 判断模块长度，关闭一个浮窗就移除整页索引。改为检查该页剩余 `#handles`，关闭幂等，失效窗口不恢复焦点。现有全局兜底仍在，不能断言存在资源泄漏。
- **ARCH-15c 列表部分 · P2 · 低**　将 `ui/nav.lua:34` 和 `ui/shelf.lua:71` 相同的只读写行与光标校正放入 UI 内已有 `list` 或 `panel`，保留各自稀疏索引与布局。

**验收**　`test_keys_nav_floats.lua`、`test_thread_view.lua`、`test_ui_list.lua` 覆盖首次进入与取消、代码和 Diff 往返、多 Thread 切换、搜索不新建、删当前行、同页两个浮窗和跨页关闭。检查原文件修改、草稿、光标、焦点、单次关闭回调。审查索引判断本身，避免兜底掩盖错误。未绑定时直接调用 `ui.open_thread()` 返回错误且不弹出引导。

### T14 冻结审查范围，先核验证据再生成正式问题

**ARCH-09a · P1 · 高**　A..B 的 ReviewRun 记录 B，默认执行树却可读到已修复问题的 C。`review/reviewer.lua:478,593` 主要传 ref 和路径，默认只读工具不能自行取两侧差异。**ARCH-09b · P1 · 高**　同文件的解析只验格式，`ghost.lua:999` 可成为 must_fix，通用评论锚点把行号截成 1。结果会误导导航、返工与增量复审。

1. `review/refs.lua` 解析 uncommitted、branch、commit、merge_base、refs 的真实比较两端。WIP 复用 `review/snapshot.lua` 的临时索引，记录 Base、Head 或快照对象、文件集合、来源和遗漏项。未落盘 buffer 明示是否包含。核对目标树版本和脏状态，复用不匹配时不派发。给只读 Reviewer 提供两侧内容、删除和重命名信息、差异和上下文，不能只改 checkout。对象丢失、二进制或超预算标为未覆盖。
2. 将证据校验放在 Review 域的正式入库之前，可独立到 `review/evidence.lua`。`file_line` 检查快照、路径、侧与范围，`command_output` 关联可查运行结果，`spec_clause` 关联有版本的条款。无效项保留原文和待核实原因，不生成可定位正式评论或加入自动返工。合法证据的 Finding、评论、跳转及任务包使用同一定位。普通评论继续允许重定位。

**验收**　`test_review.lua`、`test_review_relocate.lua` 在 HEAD=C 时检查实际可读的 B 问题和 A 原文，随后修改 WIP 仍读取冻结内容。覆盖错侧、越界、删除、旧快照、伪造命令、有效规范、脏复用树和不完整审查。部分覆盖不能显示全量通过。

### T15 恢复 ReviewRun 并同步返工状态

**ARCH-10 · P2 · 中**　`review/run_store.lua:622` 可读回 running，但 `review/reviewer.lua:807` 的跟踪只在内存，重启后可能永久显示运行。**ARCH-16b · P2 · 中**　`review/fix_loop.lua:152,480` 显式列表跳过开放状态检查，队列撤回后返工目标仍显示待处理，存在重复派发风险。

- 依据工作区、子运行和可接回的实际执行者恢复。可订阅者重新绑定，确认已结束者按运行和修订幂等收尾。失联时优先复用现有 failed 加中断原因，若引入新状态须同步枚举、迁移与筛选。保留部分结果、旧运行和手动重启入口，只读仅调整展示，禁止自动重派。
- 默认与显式选择在投递前重查所属运行、修订、开放状态和证据。保存运行、修订、Finding 集合、目标与投递 ID。向原 Thread 走 Follow-up 或明确选新子代理。用 T07 的结果更新当前状态并保留派发历史。确认撤回或发送失败才回滚，已消费、结果未知和旧回调分别处理。Plan 返工也通过同一投递结果处理，保留独立业务状态。

**验收**　`test_review.lua` 和 `test_plans.lua` 在启动后、部分结果、刚完成分别重启。检查成功撤回、拒绝、消费、重派和旧回调迟到。已解决项明确重开后才可选，重启不重复落评。

### T16 复用只读谱系与目标校验

**ARCH-15a · P2 · 中**　`thread/fork.lua:114,180,227` 与 `merge/lineage.lua:26,44,621` 重复查找 JSONL、解析最新标签和祖先，已有维护成本，未证实解析结果分歧。将只读查询放在 Thread 域，Merge 经门面调用。保留标签撤销、缺父、循环保护、跨目录定位和错误含义。Fork 创建、Merge 跨来源比较各自保留。**ARCH-15c 目标部分 · P2 · 低**　将 `merge/core.lua:57` 和 `merge/sources.lua:239` 的已有目标校验合为同域无反向依赖的函数。

**验收**　`test_thread.lua` 与 `test_merge.lua` 经公开入口读取相同的标签链、撤销、缺父及跨目录样本，得到一致祖先或明确错误。两个入口均拒绝跨项目错误目标，来源文件无改写。

## 5. Phase 3 交互与执行

T17 接通等待输入，T18 在此基础上开放 Reviewer。队列管理按 T19 自身的前置推进。新增能力与命令、菜单、局部按键同步交付。接口、事件和兼容约束见各任务。

### T17 Extension UI 对话和非阻塞通知

**P3-2a、P3-2b、P3-2c · 首批交互 · 影响高**　T06 解决底层覆盖和超时。现有 UI 仍缺请求消费者，用户无法可靠回答主 Thread 或高危子代理。`ui/extension_ui.lua` 只管显示状态、订阅和浮窗，复用 `ui/floats.lua`、`panel`、`send_keys`。`ui/init.lua` 暴露 `open_pending_ui_request`、`save_active_extension_editor`、`extension_status_segment` 并负责启停。

1. **顺序作答**　主请求经 Thread，受控请求由 `adopt` 转接。运行尚未绑定 Thread 时保留 run 入口。当前操作的 Thread 无编辑冲突时可弹窗，其他分屏、Insert 或后台请求仅显示 Needs input 和一次通知。切入目标或执行 `:PideRespondUi` 打开最早的有效请求，一次一个。窗口持有 T06 的完整标识，完成或到期后才展示下一项。焦点已移走时只更新提示。原窗口有效且用户未切走时才归还焦点。
2. **阻塞请求**　`confirm` 展示标题、正文及风险，危险操作默认 No。确认或拒绝发 `{confirmed=true/false}`。`select` 显示选项并返回所选字符串。兼容结构化选项时需明确实际值映射。`input` 单行使用 placeholder，`editor` 多行使用 prefill。文本发 `{value=...}`。Esc 发 `{cancelled=true}`。Pi 1.10.0 的 select、confirm、input 可含毫秒 timeout，按来源期限使本地过期，editor 不臆设五秒限制。请求终结、窗口关闭与主动取消共用一次性清理，避免重复回包。
3. **编辑器归属**　多行提交复用 `<C-CR>`、`<C-x><CR>`、`:PideSend`。扩展 `plugin/pide.lua` 现有分派，按当前 buffer 匹配 Comments、Merge、PR、Extension，未命中才发到 Composer。命中但校验失败时保留内容并停止分派。T18 增加 Reviewer 匹配，T24 区分 PR 创建与更新。
4. **非阻塞请求**　按实际字段处理，无响应帧。`notify.message/notifyType` 映射 info、warning、error。`setStatus.statusKey/statusText` 进入 winbar 紧凑段。`setWidget.widgetKey/widgetLines/widgetPlacement` 进入只读显示区，区分 aboveEditor 与 belowEditor。按 Thread 和 key 更新，缺内容清除。`setTitle.title` 只作显示后缀。`set_editor_text.text` 仅在未冲突时同步本 Thread 草稿，已有编辑或 Insert 中提示对比采纳。组件不进入历史、JSONL 或消息行定位，临时标题不覆盖用户重命名。reset 清理监听、窗口、超时器和缓存。
5. **CHECK-02 · P2 · 中**　`subagents/autonomy.lua:28,115,257` 用子串判风险，测试覆盖率、删除按钮帮助、查看 PR 摘要会误挂起。优先结构化风险标志，区分动作和说明性文案。普通非交互子代理询问仍按既有规则取消。语义有疑义且涉及副作用时保留人工确认，不能改为自动同意。

**验收**　新增 `tests/test_extension_ui.lua`，复用 T06 真实帧。验证 4 种对话、5 种通知、主控与受控、同 Thread 双请求按顺序作答、首项过期后第二项仍可回答、多 Thread 切换、后台焦点、取消与超时、停止、覆盖发送、编辑器冲突和重置。T20 接入删除事件时补测请求句柄、窗口和临时状态清理。`test_subagents.lua` 成对测试「覆盖率/覆盖文件」「删除帮助/实际删除」「查看摘要/创建 PR」。

### T18 Reviewer 先确定审查内容，再开放入口

**P3-1b → P3-1c → P3-1a · 第二批交互 · 影响高**　底层已有 Reviewer，但 `review/run_store.lua:184` 要求 Spec 有有效需求，直接从 Diff 进入还可能选到错误 Thread。原计划先绑定键会暴露空入口。先完成下列内部步骤，最后共同开放。

1. 在 Review 域提取需求解析，建议放在 `review/requirement.lua`，由 `pide.review.resolve_requirement_fallback(opts)` 导出。预填与 `start_reviewer_run` 使用同一实现，先解析再调用 `create_review_run`。结果含 `axes`、`requirement`、`requirement_text`、`source`、`degraded`、`notice`，启动结果附 `requirement_resolution`。保持底层校验。
2. 按下表处理来源，以实际选定的同区 Thread 为准。记录来源、完整可复审文本或可读的版本指针、修订和选定轴。展示摘要按 UTF-8 字符裁剪。禁止将 `pide-plan-patch`、系统更新、工具指令或上一轮问题包当需求。复审默认沿用已核对版本，换需求需展示差异。
3. 新增 `review/run_ui.lua`，用公开 `ui.floats` 等实现 `open_reviewer_launcher`、`open_rework_picker`、`open_rereview_picker`。保留 `:PideReview` 与 `:PideReviewScope`。显式 scope 优先，其次同区当前 Diff，否则 uncommitted。显示比较两端、执行树、承载 Thread、返工目标、轴、需求原文、模型和 thinking。无 Thread 时允许选择创建或取消，不能默选列表第一条。提交前重核 T14 快照，将 Reviewer 编辑器接入 T17 的 `:PideSend` 分派，使用发送键或确认行 Enter。成功后才发降级通知，结束后显示覆盖情况和评论入口。
4. 选择历史运行，列出仍可派发的 Finding 和修订，分别调用 `route_rework`、`start_incremental_rereview`。增量复审核对新增修订和相关影响范围，失败保留历史。接入 `:PideReviewRun [scope]`、`:PideReviewRework`、`:PideReviewRereview`、Review 菜单、只读 Diff 的局部 `R`。编辑中的代码或 Plan 不覆盖原生操作符。

| 顺序 | 需求来源与行为 |
| --- | --- |
| 1 | 两轴都关则拒绝。显式关 Spec 不自动补。启用 Spec 时，显式非法 requirement 报错，`requirement=false` 跳过发现。有效显式来源优先，单独提供非空 requirement_text 时构造 dispatch 来源 |
| 2 | 指定或当前 Thread 的 Shared Plan，取 goal、items、loose、completion。无有效内容则经 `thread.plan_doc_path` 读取同区非空文档 |
| 3 | Workspace initial_prompt、首条有效用户消息、included_summary 或 handoff_context。去掉系统信封与 Plan 快照头，跳过纯斜杠命令 |
| 4 | 仍无来源且允许 Standards 则预览明确显示 Standards only。若只要求 Spec 则阻止启动并提示补充来源 |

**UX-02 · P2 · 中**　插件基线 11 项，PRD 已写目标键表，原型引导与处理器不一致。将旧 `<leader>al/ar` 侧栏动作迁至 `<leader>aL/aR`，`<leader>ad` 打开 `:PideReview`，`<leader>ar` 仅打开 Reviewer 确认界面，避免旧习惯直接启动模型。最终前缀后缀为 `a c s S d r R L q t m M p`，共 13 项。更新 `keys.lua`、`menus.lua`、`ui/nav.lua`、全部旧键提示、用户文档及 PRD。T27 统一更新 `doc/ui.html` 的键表、分派和引导。

**验收**　`test_review.lua` 覆盖各级来源、空需求、非法输入、纯 Spec、预填后改目标、降级时机、协议过滤、复审沿用原需求。`test_keys_nav_floats.lua`、`test_comment_dock.lua` 和 `test_plans.lua` 同步旧键及数量断言。取消预览不启动模型。完整前缀只触发一次目标动作。

### T19 Queue Shelf 删除、清空、改道

**P3-3a · 第三批交互 · 影响高**　现有 `rollback_items` 会把删除内容放回草稿，直接复用会让删除、撤回与重新发送混淆。`ui/shelf.lua` 区分当前用户项和 T08 只读历史。历史仅供查看及复制，下列动作只对当前用户项开放，Thread 门面调用 T07 再核对。下表各项成功后持久化并通知，失败展示具体目标和真实结果。

| 局部键与 API | 操作语义 |
| --- | --- |
| `r` 现有撤回 | 取回可撤回的用户消息，合并正文、附件和去重后的引用，保留原草稿。首发退 draft，追问退待发追问 |
| `d` `remove_queue_item(thread_id, lane, index_or_id)` | 删除一条并回滚该次评论、返工或 Nudge，不向 Composer 添加内容。返回被移除项 |
| `D` `clear_user_queue(thread_id)` | 显示两通道数量并确认，默认取消。仅清空可确认撤销的用户项，返回数量和关联 ID，部分成功须列出剩余项。默认不回填 |
| `m` `reroute_queue_item(thread_id, from_lane, index_or_id)` | 移至另一用户通道末尾，保留 ID、快照、引用、附件、去重键及已有投递关联。重算系统折叠，评论和返工含义由各自的域解释，不回滚业务状态 |

**验收**　`test_thread.lua` 与 `test_thread_view.lua` 覆盖双通道、同文异图、流式、待输入和离线状态。切换后核对远端实际顺序、草稿、追问、ReviewRun 和系统送达次数。未知项不能误报成功。Stop、Compact 只回填确认未消费且已撤下的本次用户项。混有只读历史时操作当前项不改变历史。

### T20 Thread 搜索、重命名与删除

**P3-3b · 第三批交互 · 影响高**　Nav 缺少检索和管理入口。直接删内存表会遗留窗口、任务或目标引用，物理删除共享 session 可能破坏 Fork 和 Merge 历史。

1. `ui/nav.lua` 局部 `/` 实时按标题、工作区名、状态过滤，Esc 复原。`R`、`D` 操作当前选中 ID。注册 `:PideThreadSearch`、`:PideThreadRename [title]`、`:PideThreadDelete` 和菜单。`thread/manage.lua` 经门面暴露 `rename` 和 `delete(thread_id)`。
2. 重命名要求非空、可写，只改标题。持久化成功发 `thread_renamed`，刷新 Nav、Tabline 和 winbar，不改 ID 或会话文件名。
3. 仅从列表删除没有活跃运行和待处理投递的 Thread。空闲 Thread 无需额外 Stop。运行中、待输入或仍有活跃绑定任务时直接提示先用已有 Stop，停止失败或结果不明时保留记录。历史消息与当前待投递项分开判断。一次确认说明会移除的本地记录、草稿以及保留的会话文件。无强删参数或命令变体，始终保留 JSONL、其他 Thread、代码和 worktree，不扫描全项目谱系决定是否删文件。
4. 预选同区有效页或来源页，列表保存成功后发 `thread_deleted`。UI 解除受控窗口固定、切走并清理该项页签与 scratch。`ui/extension_ui.lua` 订阅删除事件并清理对应对话框、计时器、statuses、widgets 和标题。写入失败保留记录和窗口。评论、ReviewRun 与后台历史保留原目标，重派需明确重选。后台记录的失效目标由 `ui/shelf.lua` 展示，Background 不订阅 Thread 事件。

**验收**　`test_thread.lua`、`test_thread_view.lua`、`test_extension_ui.lua`、`test_merge.lua` 核对过滤后操作对象、只读、取消、运行中拒绝、停止失败、停止后删除、当前固定窗口和重启。检查关联历史可解释、同页其他窗口不受影响、目标 UI 状态已清理、共享祖先和会话文件原样保留。

### T21 Composer 引用的采集、预算与重放

**P3-3c · 第三批交互 · 影响中**　已有图片和选区提问，但缺文件、buffer、diagnostics、Git diff 的统一入口。`thread/runtime.lua` 与 `thread/queue.lua` 分别构造发送文本，若重放时重读文件，用户确认的内容可能改变。

1. `ui/composer_context.lua` 提供文件、普通 buffer、诊断、Git diff 和管理已选项五个动作。Workspace 文件排除 `.git` 和 `.pide`，显示来源、路径、是否未保存或已失效。复用 `⋯` 菜单。原定 `<C-x>f/b/d/g/r` 仅考虑 Composer 局部映射，先查模式和冲突，保留 Insert 原生补全与 `<C-x><CR>`，不扩大全局前缀。
2. `thread.add_composer_ref/remove_composer_ref` 管理有类型、工作区、来源标识的引用，兼容旧字符串、评论和选区。winbar 显示 `refs(N)`，允许查看与移除。发送时冻结一次，明确选择到发送期间的版本变化。UI 提供需要编辑器的采集结果，Thread 统一组装和计量，Thread 不得加载 `pide.ui` 门面或其内部模块。
3. 每条最多 4 KiB、合计 12 KiB 作为初始预算，按 UTF-8 边界截断，并提示截断、已失效或未纳入项。区分原文、展开快照和展示摘要。立即发送、排队、改道、重放走同一构造入口，同一投递复用快照，系统折叠独立处理。确认接受后清本次草稿引用，失败保留，撤回去重恢复。展示摘要可展开，不向 transcript 重复写上下文。

**验收**　`test_thread_view.lua`、`test_thread.lua` 逐类验证，大文件和多字节文本不超预算。排队后修改源内容再改道，实际发送仍是原快照。覆盖空输入、过期 buffer、跨区切换、插入模式补全和撤回后重新编辑。

## 6. Phase 3 PR 生命周期与工作区状态

### T22 PR/CI 查询与显式 Watch

**P3-4a · 交付基础 · 影响高**　现有 `pide.pr` 主要支持创建。`pr/gh.lua:165,341` 有同步等待，`config.lua` 尚无 pr 和 workspace 段，组合根注册 PR 时没有调用现有 `pr.setup`。直接在 Tabline 调这些入口会卡住编辑。只按 ws_id 缓存还会把上个分支的状态展示在新分支上。

1. 在 `config.lua` 增加 `pr.watch_interval_ms`，默认 30000，整数且至少 5000。`lua/pide/init.lua` 调用 `pr.setup(cfg.pr)` 并在 reset 清理旧 provider、订阅和进程。`health.lua` 提示实际可用性，缺 gh 不妨碍本地 Thread。
2. 给 `pr/gh.lua` 增加真正异步的可注入 runner，复用进程抽象。查询 PR 编号、URL、标题、正文、状态、Draft、review decision、merge state、源和目标仓库与分支、源提交 `headRefOid`、合并或关闭时间、检查明细和变更统计。按需使用 `pr_view`、`pr_checks`、`api`，统一处理不可用、未认证、超时和解析错误。不能只把同步等待包装进 `vim.schedule`。
3. `pr/status.lua` 持有状态、采样时间、在途查询和 Watch。通过 `pide.pr` 提供 `refresh_status`、`get_cached_status`、`format_tabline_badge`、`on_event`、`start_watch/stop_watch/is_watching`。UI 调刷新只接收启动结果，最终数据由回调或 `pr_status_changed` 到达。按实例、仓库、分支、PR 编号和 Head 校验身份，首次发现时核对查询上下文后建立关联。合并同目标在途请求，手动刷新可绕过旧缓存，丢弃切分支、换远端、重开 PR 和重置前的迟到结果。
4. 默认按需拉一次。组合根向 UI 注入只读徽章 provider，重绘只读快照。区分未知、无 PR、无检查、等待、失败、通过、Draft、Closed 与 Merged。明确显示陈旧状态。命令 `:PidePrWatch` 和面板开关才启动轮询，`:PidePrWatchStop` 随时停止。检查终态无待处理项、PR 关闭或合并、连续失败达到约定上限时停表并发 `pr_watch_stopped`。建议上限三次。切目标、退出、reset 释放 timer 与查询句柄，重启不续订。

**验收**　`test_pr.lua` 用可控时序 runner 比较连续重绘零调用、普通刷新一次、并发查询合并、旧结果失效、检查缺失、认证失败及 Watch 停表。Windows 与 Linux 验证退出无挂起进程。T12 的 Git 渲染回归仍需通过。

### T23 PR 面板、远端评论和 CI 排障

**P3-4b 第一部分 · 影响高**　已有本地评论模型不能直接容纳远端审查线程。`comments/state.lua:547` 固定 reviewer 来源，`comments/store.lua` 未持久化远端标识，sent 且没有追问的记录不能直接投递。只读 PR 摘要也不足以确认行级线程是否解决。

1. `pr/panel.lua` 复用 `pide.ui.panel/list` 展示仓库、PR、链接、状态、审核、合并条件、检查明细、未解决线程和每项操作的可用性。`pr.open_status_panel` 接 `:PidePrStatus`，`:PidePrComments` 打开评论预览。局部 `r` 刷新、`w` Watch、`c` 评论、`i` 排障、`q` 关闭。后续动作随 T24、T25 激活。
2. `pr/comments.lua` 的 `fetch_review_comments` 优先经 `gh api graphql` 查询 `pullRequest.reviewThreads` 与回复，分别处理两级分页。保存 thread ID 与 isResolved、评论 ID 与回复关系、作者、原文、路径、当前和原始位置、侧、版本、hunk、过期状态。信息不全显示未知。不得从顶层 comments 或单条回复猜整条线程已解决。
3. 经 `import_review_comments` 预览后选单条或全部。Comments 新增公共导入方法，更新构造、序列化、恢复、展示与提示拼装。以主机、仓库、PR 和远端评论 ID 跨重启去重，保留线程关联。`origin=pr_review`，初始 sent、pending，远端作者和内容作为不可改来源。旧行无法定位时保留原文并标过期。追加用户追问后才能按现有规则勾选、投递或派发子代理。重复拉取不覆盖本地草稿。导入后本地追问、解决与重开都只改本地。保留跳转到原 PR 的链接，在 GitHub 处理远端回复与解决状态。
4. `pr.investigate_ci` 从失败 check 定位 workflow run，经 `run_view_failed_log` 取有界摘要，展示失败步骤、日志出处、提交和复验建议。用户选择 Follow-up 或新子代理后才派发，重新查询结果确认是否修复。无可读日志或非 Actions 检查保留来源链接与原因。

**验收**　多页回复、同号跨仓、权限不全、旧行、重复导入与重启、追问和子代理分发均用 `test_pr.lua`、`test_comments.lua` 核对。导入、追问、解决和重开均不写远端。错误日志仅附于所选任务，取消无派发。

### T24 同步 Base、更新 PR 与图片引用

**P3-4b 第二部分、P3-4c 图片引用 · 影响高**　阶段二只有创建预览。`pr/preview.lua` 的单一编辑状态不能自行区分创建和更新，错误路由会覆盖草稿或写到其他 PR。复用现有仓库内图片路径，允许在 Markdown 正文中直接粘贴已有图片链接。

1. `pr/lifecycle.lua` 编排 `sync_base` 和 `update`，复用 T03 的目标绑定和 T22 的异步 runner。面板 `s/e` 对应 `:PidePrSyncBase`、`:PidePrUpdate`。同步前展示工作树、分支、基准和操作方式。确认后获取最新 base，核对 ahead/behind、脏树、活跃 Git 操作和冲突。实际基准变化时重新确认，再执行获准的 merge 或 rebase。遇冲突停下并列文件，不静默 abort、覆盖或继续推送。
2. 载入实际 PR 的标题和正文，预览记录操作种类、目标与原远端版本。`:PideSend` 命中正确编辑器，仅提交经确认的最终标题和正文。远端编辑发生变化时保留用户输入，提示重新比较。创建、更新、关闭、返回使用独立上下文。执行 `pr_edit` 后复核结果。
3. 保留 `pr/body.lua` 已有的相对路径图片处理。创建、更新及再次生成预览时，不能把用户手填的 Markdown 链接当作本地路径丢弃，也不能覆盖用户编辑的媒体段。选择本地图片不会触发外部上传。

**验收**　覆盖换目标、同步冲突、编辑期间远端变化、仓库内图片与手填链接共存、连续编辑及取消。核对工作树、草稿和实际命令参数。未确认时写入次数为零，预览和选图不向外部发送文件。

### T25 独立核查后执行 PR 终态操作

**P3-4c · 交付写操作 · 影响严重**　CI 通过不能证明提交已全部推送、目标分支正确或审核完成。错误的 Merge 或删分支会影响协作者。由 `pr/preflight.lua` 汇总事实，`pr/lifecycle.lua` 执行获准操作，`pr/gh.lua` 只封装命令与结果。UI 只展示与收集选择。

| 面板动作和公共入口 | 执行前检查与结果 |
| --- | --- |
| `R` `mark_ready` | 对当前开放的 Draft 核对目标、最新 Head 与授权摘要，执行 ready 后重读 Draft |
| `M` `merge`、`:PidePrMerge` | 返回 checklist。核对仓库、PR、Base/Head、干净工作树、本地与远端 Head 一致、非 Draft、冲突及可合并性、审核决定、检查、文件数和增删行、未解决本地评论和远端线程。展示未知与阻断原因，用户选择 squash、merge 或 rebase |
| `o` `reopen` | 仅对可重开的 closed PR 操作。重新核对源分支和目标，已合并不能按关闭处理 |
| `B` `delete_remote_branch` | 明示实际源仓库、远端、完整 ref 和当前 SHA。拒绝默认或受保护分支。已关闭也需查分支是否有新提交或被其他工作引用。仅按已确认对象删除，活跃 PR 的例外见 D-F |

T03、T24、T25 的 PR 及分支写入口均检查 `authorized=true` 和与当前操作一致的确认内容，交互默认取消。合并时优先使用 `gh pr merge --match-head-commit <sha>` 约束 Head，不能核实时按 D-F 处理。区分请求被接受、进入合并队列、已合并和结果未知。每项操作后主动单次刷新，不自动开启 Watch，不自动删分支。只有重新查证的终态才通知 T26。

**验收**　模拟绿灯但脏树、未推送、冲突、Draft、审核阻断、检查未知、Head 变化、已关闭但分支复用、默认分支、取消和重复点击。核对每个写 runner 的精确目标与调用次数。受理或排队不能显示已合并。

### T26 可逆的 Workspace Settled

**P3-4d · 可与 T23–T25 并行 · 影响高**　Settled 只表示可收起，保留目录、Tabpage、会话和评论。仅允许用户主动 Park，或由新鲜、已核实的 PR 合并和关闭结果触发。合并请求刚被受理、缓存陈旧或项目长时间没有操作均不触发收起。

1. `workspace/settled.lua` 负责判定，`workspace/lifecycle.lua` 通过 T01 的 `persist_meta` 保存 `settled`、`settled_at`、`settled_reason`，原因限 `manual`、`pr_merged`、`pr_closed`。`workspace/init.lua` 在所有打开路径恢复，旧记录默认未收起。只读和读取失败不重写。
2. 组合根注入 `workspace.set_pr_state_provider` 与活动查询，订阅 T22 的 `pr_status_changed`。`evaluate_settled` 只自动处理可写、未归档的 Managed。检查实际项目、分支、PR 编号、最新终态及工作区实例相符。运行、待输入、活动投递、子代理、后台任务、脏树、未保存 buffer 或关键信息未知时保持原状。状态从忙转闲时仅在证据仍有效时重算，禁止启动隐式 Watch。
3. **核对源分支**　比较本地 HEAD 与对应 PR 已核实的 `headRefOid`。`workspace/lifecycle.lua:129–148` 的 ahead 可能相对 base 分支计算。Squash 或 Rebase Merge 后，即使本地等于已推送的源提交，相对 main 也可能领先。不能用该计数认定有未推送工作。源提交不同或无从核实时不自动收起，保留手动入口。
4. `park`、`reactivate` 对应 `:PideWorkspacePark`、`:PideWorkspaceReactivate` 和菜单。Default 禁止 park，External 不自动收起，手动边界见 D-F。用新消息、文件保存、后台任务或子代理启动、显式切换和恢复信号调用 `workspace.touch_activity`，仅触发必要的再激活，不维护空闲倒计时。只在状态变化时发 `workspace_settled` 或 `workspace_reactivated`，列表提供恢复入口，不切走当前焦点。
5. 对已处理或早于再激活的同一 PR 终态，不因下一次刷新重复收起。可按仓库、PR 编号、源提交和合并或关闭时间识别该次终态，保存必要的已处理标识。重新打开后再关闭属于新的终态。复用已有活动事件，若新增 `BufWritePost`，随 `workspace.reset()` 与退出清理监听。无需空闲计时器、全局文件监控或终端活动采样。归档仍走原有预览及确认。

**验收**　`test_workspace.lua` 和 `test_pr.lua` 覆盖三类工作区、只读、损坏元数据、手动 Park 与恢复、关闭或合并时忙或脏、复用分支、恢复后旧回调、重启再次刷新和重复 setup。用临时仓库验证普通合并、Squash、Rebase 后本地仍等于 PR Head 可收起，再增加一个本地提交则不可。无 PR 时无论经过多久都不自动收起。每次真实变化只发一次事件，目录和历史不变。

## 7. 原型、决策与最终验收

### T27 核对产品操作与原型

**UX-03b · P2 · 中，仅原型**　`doc/ui.html:1127,1358,2121,3201` 切换到 t2 后高亮标签仍绑定 t1，实际发送到 t2。`:1914` 还会把空输入替换为演示指令。让同区活动页签、正文、草稿、队列和发送使用同一 Thread ID，切换时一次更新。演示内容改为主动填入。空提交无消息，切换回来各自草稿仍在。没有证据表明插件按此路径误投。

**UX-05 · P2 · 中，仅原型**　`doc/ui.html:978,1209` 固定 140 列，浏览器从 1,400 px 缩至 760 px 仍分双栏。根据实际等宽字符宽度和可用区域动态计算，尺寸改变和侧栏开闭后重算。对照 `review/session.lua` 的有效列宽与 78 列边界，防止侧栏开关造成布局振荡。窄屏保留可切换的评论栏、Base/Modified、选中侧与锚点。

**UX-02 · P2 · 中，完成 T18**　从一份原型动作表生成引导和分派。只在约定模式解析前缀，命中后不再触发中间字母的本地键。Esc、无匹配或完整动作才结束引导。尚不可演示的功能清晰标明。同步 T09 的追问、T13 的新建与返回、T18 的审查确认、T19–T21 的键位和发送规则。

**验收**　真实浏览器按代码、Diff、Plan、Thread、Composer 逐项走键表，特别检查 Space a r、Space a p、Space a q。t1、t2 各留一份草稿，切换、提交、点击高亮页签验证目标。宽屏缩窄、开关 Dock、跳到 Base 评论、切回 Modified 再放宽，记录截图与所选位置。事件模拟不能替代尺寸或键盘焦点实测。PRD 与原型中其他受影响的入口由对应功能任务同步。

### 已定范围与实施边界

执行文首的本期范围。ARCH-13a 维持 P2。D-E 涉及的追问保留、13 项键表、Composer 原生补全和删除后保留会话文件均已确定，不需要再次选择。

下列事项适用 [项目决策边界](../../AGENTS.md)。表中给出可先做的工作和触发讨论的具体条件。只在实际涉及相应高风险变更时确认，其他任务可继续。

| 位置 | 可以直接开展的工作 | 涉及以下变化时先确认 |
| --- | --- | --- |
| D-A · T01、T04 | 读错保留原件，验证锁竞争与正常退出。无法确认独占时不写 | 自动回收方式或退出失败后的持久化策略变化。比较保留锁并提示与有可靠互斥的自动回收 |
| D-B · T05、T08 | 按现有项目位置和实际工作树根核对来源，不明确时保留原记录 | 新增持久 UUID、自动认领迁移目录或改写不兼容的旧数据 |
| D-C · T06 | 按 Pi 1.10.0 实际帧验证，保留现有调用方式 | 提高最低支持版本、改变公共返回值含义或引入旧协议分支 |
| D-D · T10、T11、T17 | 显式执行目录不变，区分重载与真实修改、说明与危险操作。保持原授权边界 | 放宽自动提交条件、改变共享目录权限或降低高危确认要求 |
| D-F · T25、T26 | 仅对核验通过的明确目标执行获准操作。合并条件未知时停止，保留开放 PR 的源分支，External 不自动收起 | 团队所需的合并检查与警告边界、开放 PR 的删分支例外、允许 External 手动 Park。不得绕过仓库保护 |

### 交接记录模板

每次只填写已完成或受阻的任务，附可定位的改动与结果。后续执行者从首个前置已通过的任务继续。

| 任务与状态 | 基线和变更提交 | 复现与验收证据 | 接口、数据与文档变化 | 未验证项或阻塞原因 | 下一任务及前置 |
| --- | --- | --- | --- | --- | --- |
| Txx · 待做 / 进行中 / 通过 / 受阻 | 提交号或工作区补丁 | 命令、平台、关键结果 | 受影响的调用方和文件 | 缺少的证据与恢复条件 | 任务号和已通过的前置 |

### T28 集成验收与交接

每个任务都要先跑受影响测试，再在合入前执行完整检查。下列单测命令以 Workspace 为例，替换为该任务列出的文件。测试通过公共门面，只有 `tests/test_workspace.lua` 可按现有白名单访问底层存储。保留 `tests/arch_guard.lua` 的层级、封闭域与无环检查。不要为了通过新用例而放宽守卫。

```sh
nvim --headless -u tests/minimal_init.lua -l tests/test_workspace.lua
nvim --headless -u tests/minimal_init.lua -l tests/smoke.lua
make check
make test
git diff --check
find lua/pide -name '*.lua' -exec wc -l {} + | sort -nr | head
```

| 集成场景 | 必须核对的结果 |
| --- | --- |
| 历史与目录隔离 | 并发单写、失效锁交错、先后重开、同名双仓反序、损坏 workspace.json 后重命名、只读和 reset。检查原始字节、目标和回调，损坏元数据不得被默认值覆盖 |
| Pi 与投递 | 真实无模型扩展验证顺序作答、过期和五种通知。mock 验证重试、丢回执、T08 旁路与 T11 的 Plan 更新。检查旧指令未投递、当前有效消息只执行一次。获准后用真实模型核查多轮工具和实际消费模式 |
| Plan 与 Reviewer | 以有未提交修改和历史 A..B 的临时仓库分别审查。核对实际读到的文本、需求版本、证据、返工撤回、增量范围、批准修订和最终提交树 |
| 交互与生命周期 | 真实终端验证首次进入、返回、焦点、原生键、编辑器归属、停止后删除、JSONL 保留、队列与上下文预算。浏览器验证 T27。对照 Squash 后的源提交、手动恢复和重复刷新，核对无误收起、无残留监听 |
| PR 交付 | 默认使用 runner。仅在明确授权的测试仓库走创建、查询、Watch、单向导入、修复、更新、Ready、Merge、重新查询与 Settled。重开和删除远端分支分别授权。取消、目标变化和未知结果均有独立用例 |
| 架构与平台 | smoke 和全量测试经过 Linux 与 Windows CI。复核超长文件剩余职责、四组重复代码、所有新增 require 和订阅释放。重复 setup/reset 无双监听。记录未覆盖平台及真实服务验证 |

**完成条件**　每个必交任务都应有通过证据。若某项受阻，标明影响的任务、剩余验证与恢复条件，保持未完成状态。T28 按任务表自下而上追溯至 T00，检查所有分支的实际交付。不能以单测绿灯代替真实终端、真实 Pi、OAuth 或 GitHub 操作。未获授权的外部验证列为待验。用户操作同步 `README.md` 和 `doc/pide.txt`，产品流程与交互同步 `doc/prd.md`、`doc/ui.html`，架构注入变化同步 `AGENTS.md`。在对应 Issue 中记录通过证据、决策、验收结果和剩余风险，核对共同合入条件与同批发布约束。
