# pide.nvim 综合评估

- **评估日期**：2026-12-19
- **评估范围**：`doc/prd.md`（需求）、`doc/ui.html`（交互规格原型）、阶段一/二已落地代码（`lua/pide/**`、`plugin/pide.lua`、`tests/**`）、`doc/plans/phase3.md`（阶段三计划）
- **验证状态**：`make check` 通过（luacheck 139 文件 0 警告 / 0 错误，`stylua --check` 干净）；`make test` 21/21 测试文件通过。其余结论基于静态阅读；未做真实 Pi、OAuth、Windows 终端与真实 GitHub 的端到端验证。

## 总体结论

项目整体工程纪律高于同类 Neovim 插件：架构有可执行的静态门禁、lint 零警告、测试全绿、PRD / 交互原型 / 阶段计划三件套齐备且互相引用。主要风险不在代码质量，而在三处规格与实现的口径漂移，以及一处地基级性能缺陷。

| 维度 | 评价 | 关键依据 |
| --- | --- | --- |
| 需求设计 | 良好，4 处缺口 | 概念与语义闭环扎实；缺非功能需求与部分验收 |
| 交互设计 | 方向正确，但不可作为可执行规格 | 核心回复链路不可触发；13 项键位只实现 11 项 |
| Phase 1/2 实现与架构 | 良好，2 个严重缺陷 | 门禁严格、测试通过；tabline 同步执行 git、review 崩溃残留 |
| Phase 3 计划 | 良好，4 处必补 | 关键断言经核实属实，但漏配置注入与 schema 扩展 |

---

## 1. 需求设计（doc/prd.md）

### 1.1 合理之处

- **概念边界清晰**：概念表显式区分 Project / Workspace / Thread / Thread Branch / Turn / Comment / Plan / Artifact / Fork / Merge，并说明 Workspace 不是 Git worktree 的同义词。
- **对上游能力边界诚实**：§8.1 明确 Pi 没有原生多 session merge，跨 Thread Merge 是 pide 自身能力，不得宣传为 Pi 原生能力。
- **难语义写成闭环**：评论全生命周期（`draft` → `sent` → 待确认 → `Resolved` / `Reopen` / `dismissed`）、已发送的 `user`/`agent` 消息不可修改、`Resolved` 评论不再随后续问答发送、系统队列 `queue.system` 与用户队列隔离、Merge 只组织上下文不合并代码。
- **原则可执行且被遵守**：`workspace/storage.lua:11,59` 把 `.pide/` 写入 git `info/exclude` 而非污染用户 `.gitignore`；`workspace/buffer_guard.lua` 保护带 `[+]` 的未保存 buffer。

### 1.2 问题

1. **非功能需求缺失（中等）**：没有性能预算（长 transcript、大 diff、多 workspace）、没有资源硬上限数值（§8.3 只写"递归深度、并发上限由宿主统一硬性限制"，未给数值与验收方式）、没有 `.pide/` 数据保留策略、没有 Agent 权限与安全模型。
2. **验收标准覆盖不均（中等）**：§14 对 Comments、Fork & Merge、Workspaces & Plans、UI 有逐条可测标准；§5.3（恢复、compact、搜索、删除）、§8.3（子代理预算与自治边界）、§9（后台命令 start/list/output/stop、精确停止、宿主退出清理）、§11.3（分步提交）几乎没有验收条目。
3. **Remote Project 无归属（中等）**：§3 与 §4.1 定义了远程 Neovim / SSH / Tailscale 项目，但三个阶段表都没有它，§14 也没有验收；`lua/` 中不存在 ssh / tailscale 相关实现（仅命中 git remote）。应删除或明确标为范围外。
4. **键位口径漂移（低）**：§12.6 写"当前 `<leader>a` 键位共 13 项"，而 `lua/pide/keys.lua:20-84` 只有 11 项（`r`=Comment Dock、`l`=Thread Nav、无 `d`），`README.md:105-106` 与 `doc/pide.txt:166-167` 仍是旧键位。PRD 已先于代码与用户文档改成目标态，"当前"应改为"阶段三目标"并标注生效批次。
5. **关键机制未写入 PRD（低）**：§12.6 说工作区切换由 tabline 完成，§12.1 又说 tabline 是 buffer 页签、只有 Workspace 使用原生 Tabpage。实现是两层 tabline（`ui/tabline.lua:676-682` 同时渲染 buffer 页签与 `[n/m]` tabpage 指示），PRD 未描述该机制。

### 1.3 建议

- 增加非功能需求章节：性能预算、子代理递归深度与并发上限、后台命令数量与日志上限、`.pide/` 保留策略、Agent 权限模型。
- 明确 Remote Project 归属。
- 为 §5.3、§8.3、§9、§11.3 补验收条目。
- 修正 §12.6 键位口径，并补充两层 tabline 的机制说明。

---

## 2. 交互设计（doc/ui.html）

### 2.1 合理之处

- 单一字符网格、代码区仅注册 `<leader>a` 前缀、只读面板才使用局部短键，明确不覆盖 `c/C/r/gd/gt/gq/<C-w>`（`doc/ui.html:3267-3270` 会提示"原生 Vim 键未被覆盖"）。
- 评论主干存在：草稿 → 勾选 → `T` 选目标 → `s/S` 投递 → `Enter` 定位与浮窗 → `e/r/R/t`（`:1490-1783`、`:2913-2948`）。
- Stop / Compact 排空回填草稿并保留 `queue.system` 的方向正确（`:1862-1899`）。

### 2.2 严重问题

1. **核心闭环在原型中不可走通**：`simulateAgentReplyComments`（`:1831`）与 `simulateAgentWrite`（`:2029`）全文件只有定义、无任何调用，也没有按钮或定时器。新发评论永远停在"处理中/已排队"，Agent 按 `[C-<id>]` 拆解回复、待确认、`moved`/`outdated` 均无法演示，而这是 PRD §6.6 的核心能力。
2. **13 项键位只实现 11 项**：规格表（`:684`）与引导条（`:2870-2886`）列出 `r`=AI 审查、`p`=Plan doc，但 `space_a` 分支（`:3110-3124`）只有 `c/s/S/q/t/m/M/a/d/R/L`；该分支对未匹配键直接 `return`，按 `r`/`p` 静默无效。
3. **Shelf 键盘不可达**：`<Space>aq` 调用无参 `toggleShelf()`（`:3117`），而 `toggleShelf(tab)`（`:1984`）仅在带 tab 参数时设置 `focusedPane = "shelf"`；无参调用只翻转 `shelfOpen`。Shelf 的全部局部键（`Tab/1/2`、`j/k`、`r` 撤回、`X` 停止）被 `focusedPane === "shelf"` 门控（`:3143` 起）。键盘用户打开 Shelf 后无法撤回队列或停止后台命令，违反 PRD §12.3。

### 2.3 中等问题

- **焦点状态不自洽**：`toggleLeftNav` 关闭时无条件把焦点还给 code（`:1968`），在 Thread 视图下落到隐藏分支；`jumpToCommentLocation`（`:2070`）在 Thread tab 中切换 centerMode 但不换 tab，浮窗无 `returnPane`，关闭后只能回 code（`:2015`）；Thread 内 `Tab` 只改 `activeThreadId`（`:1127`），tabline 标签不同步。
- **点击依赖掩盖键盘缺口**：代码行、Dock 行、Merge 源行、Tree 行、Shelf 行均依赖 `onclick`；Thread / composer 的 `⋯` 菜单（`:2705-2718`）只有 onclick，而 Stop / Compact / Interrupt / 模型 / Tree 都位于该菜单内。真实 buffer 中必须改为 cursorline + 局部键。
- **缺 PRD 要求的能力**：无 Plan buffer、Plan 评论与 Plan Review（PRD §6.1 要求三类来源同一流程）；无 reviewer finding；队列缺 Clear、删除单条、Steer ⇄ Follow-up 改道（PRD §5.2）；Thread 缺历史、搜索、重命名、token 成本；Background 缺 `<CR>` 查看日志与命令列；Tree 节点为全局固定 3 个（`:1016`），`spawnSubagentFromTree`（`:2332`）只改状态不创建 Thread。
- **状态机漏洞**：待发追问状态下按 `r` 会静默丢弃 `draftFollowUp`（`:1189`）；queued / processing 时按 `r` 无反馈但浮窗仍提示"r Resolved"（`:2940`）；dismiss 后 `restore`（`:1181`）无入口；`sendTargetById` 找不到目标时静默回退当前 Thread（`:1683`）；多行评论只在首行渲染锚点（`:2212`）；评论 ID 按当前 workspace 评论数生成（`:1564`），跨 workspace 可能冲突。
- **窄屏策略不足**：Dock 356px、nav 215px、Shelf 176px、composer 112px 在 80×24 下不可用；仅对 diff 做 `<78` 列单栏切换（`:1209`），缺少 Dock / nav / Shelf 的折叠优先级，也未提 `winfixwidth` / `winfixheight`。评论浮窗定位只按 `min(20 + line*20, 420)`（`:2888`），无滚动、底部翻转与 resize 处理。

### 2.4 结论

原型适合作为视觉与键位意图参考，但当前不能作为可执行交互规格。PRD 在多处比原型更完整。修复 2.2 的三条后再冻结规格。

---

## 3. Phase 1/2 实现与架构

### 3.1 合理之处

- **架构门禁严格且可执行**：`tests/arch_guard.lua` 自带 Lua 词法分析（跳过注释与字符串）、同时识别 `require` 与 `v:lua.require` 回调、按 `DOMAIN_RANK` 禁止越层与同层依赖（review ∥ merge）、校验封闭域、域内环与测试白名单，并含自测断言（`:561-764`）。
- **状态所有权与持久化清晰**：thread、subagents、background、comments、review、workspace 各有独立 store，原子写 + 临时文件清理 + 单写者锁（`workspace/lock.lua`），`VimLeavePre` 释放锁（`workspace/storage.lua:44-53`）；崩溃恢复覆盖 workspace、background、subagents、thread（活跃态归一为 `interrupted`，`thread/init.lua:1089`）。
- **组合根注入一致**：`lua/pide/init.lua` 注入 ui actions、workspace 活跃任务、comments review 回调，`ui` 与 `workspace` 不反向引用上层域。
- **跨平台分支明确**：Windows 使用 cmd.exe、taskkill 与 Job Object（`process.lua`），非事后补齐。

### 3.2 严重问题

1. **tabline 渲染路径同步执行 git**：`ui/tabline.lua:681` 的 `render` → `workspace.get_status`（`workspace/init.lua:491`）→ `lifecycle.get_status`（`workspace/lifecycle.lua:167`）→ `compute_git_status`（`:109`）→ 4–6 次 `util.run_git`，而 `util.run_git` 使用 `vim.system():wait()`（`lua/pide/util.lua:264`），无任何缓存。每次 tabline 重绘都会同步 fork 多个 git 进程。这同时违反 `doc/plans/phase3.md` 的全局不变量 #3（渲染路径不执行同步 gh / git）。
2. **review run 崩溃后卡在 running**：`review/run_store.lua:622` 恢复时 `status = M.VALID_RUN_STATUSES[raw.status] and raw.status or "failed"`，`running` 是合法值因此原样保留；thread 恢复会把活跃态归一为 `interrupted`（`thread/init.lua:1089`），review 无对应处理。崩溃后 ReviewRun 无法重跑或增量复审。

### 3.3 中等问题

- **L4 门禁豁免与 AGENTS.md 表述失准**：`tests/arch_guard.lua:399` 的 `src.domain ~= "L4"` 使 L4 整体免于层级检查，因此 AGENTS.md 中"L4 entry points call only `pide.pr`"既未被门禁约束，也不符合实际（`lua/pide/keys.lua:2-4` 直连 ui / menus / util / comments；`plugin/pide.lua` 直连 comments / merge / ui / review；`lua/pide/menus.lua:2-5` 直连 thread / ui / workspace / merge）。
- **门禁盲区：动态 require**：仅识别字面量 require 与两种 v:lua 启发式（`:233-310`）。`lua/pide/init.lua:18,21` 的 `require(mod_name)` 与 `tests/test_subagents.lua:891,901` 的 `require("pide." .. name)` 均可绕过；后者实际使测试穿透了封闭域。
- **门禁不约束对象别名**：`thread.get` / `thread.list`（`thread/init.lua:1749,1755`）、`workspace.get` / `workspace.list`（`workspace/init.lua:646,651`）、`comments.get`（`comments/state.lua:1032`）、`subagents.get`（`subagents/init.lua:380`）返回活表；`merge/init.lua:12-54` 与 `ui/init.lua:298-345` 重导出内部表。`workspace/lifecycle.lua:121` 在读取状态时回写 `ws.branch`，属隐藏副作用。
- **上帝模块与巨型函数**：`thread/init.lua` 1932 行、70+ 公开函数；`ui/subagent_create.lua` 1826 行，其中 `open_form` 自 `:859` 起约 960 行；`review/session.lua` 1428 行混合布局、渲染、winbar 与侧栏。600 行以上的文件超过 30 个。
- **其他同步阻塞点**：`pr/gh.lua` 默认 `vim.wait` 15s、`review/snapshot.lua:38-73` 打开时同步 commit、`thread/runtime.lua:464,522` 同步 RPC 5s、`process.lua:780-788,918-950` 停止时秒级等待。
- **重复实现与散落常量**：git / gh 执行封装存在多套语义不一的实现（`util.run_git`、`pr/preflight.lua`、`pr/gh.lua`、`thread/step_commit.lua`）；`.pide/` 路径与 `pide-plan-patch`、`<pide-system-updates>`、`[C-` 协议字符串散落于 10+ 文件；buffer 变量契约（`pide_diff_*`、`pide_ws_id`、`pide_source_type`）跨 5 个文件读写且无共享 schema；序列化 build / serialize / normalize 三处逐字段镜像，易漂移。
- **注入机制不统一**：组合根回调表、`ui/init.lua:25-31` 的 `set_open_*`、`thread/init.lua:1029-1131` 的 `adopt_hooks`、事件 emitter 四种并存。
- **CI 不执行 lint**：`.github/workflows/ci.yml` 仅运行 `make test`（ubuntu 与 windows），不运行 `make check`。
- **版本守卫仅在 health**：`lua/pide/health.lua:12` 检查 `nvim-0.12`，`pide.setup()` 不做硬拦截。
- **测试缺口**：`merge/handoff.lua`（1344 行）中的 `handoff_to_worktree` 与 `request_side_workspace` 无直接测试调用。

### 3.4 与 PRD 阶段一/二范围的差距

除 `doc/plans/phase3.md` 自述的 5 条断层外，核实到的真实缺口为：

1. 独立 reviewer 与修复循环没有用户入口（阶段二明确承诺）：`review/init.lua` 导出 `start_reviewer_run` / `route_rework` / `start_incremental_rereview`，但仅被内部与测试调用，`plugin/pide.lua` 无 `:PideReviewRun`，`keys.lua` 无对应键位。
2. 子代理高危交互无 UI 消费，且 `thread/adopt.lua:161-162` 的 `build_controller` 只绑定 `respond_ui`、缺少 `extension_ui_response`。
3. 崩溃恢复在 review 与 step_commit 上不完整。

其余阶段一/二承诺（Default / Managed Workspace、双 buffer Thread、uncommitted Diff 评论、评论侧边栏、当前节点 Fork、common-prefix 与混合来源 Merge、Shared Plans、基础 PR 创建、系统结果回传）均有对应实现。

---

## 4. Phase 3 计划（doc/plans/phase3.md）

### 4.1 合理之处

- 四批次可独立合入，每批带验收与测试清单；"明确非目标"边界清晰（不做 ACP 多后端、Spec Graph、内置 Skills、Scratch Workspace、`pi-subagents` adapter）。
- 关键设计决定给出理由与边界：D3 的四级 fallback 优先级明确到"显式参数非法直接报错、不静默回退"；D4 强调后台 Thread 不抢焦点；D6 明确 `queue.system` 不可被用户操作影响。
- 契约层（跨域 API、事件、配置项、Ex 命令、局部键）可执行，并要求不新增顶层封闭域、不让 `ui` / `workspace` 直接 require `pide.pr`。

### 4.2 已核实的断言

- **D4 断层属实**：`thread/adopt.lua:161-162` 的 `build_controller` 只绑定 `respond_ui`；`thread/init.lua:727-757` 的 `extension_ui_response` 含 `validate_ui_reply`、状态回切、`resync_unmounted_on_resume`（`:745`）与失败回滚，而 `respond_ui`（`:785`）委托的 `thread/ui_requests.lua:29-45` 三者皆无。两条路径是同一操作的分叉实现。
- **D3 前提属实**：`review/run_store.lua:184-196` 在 spec 轴开启且 `requirement == nil` 时直接报错；`pide-plan-patch` 协议指令存在于 plan 快照格式化路径，首条用户消息剥离是必要的。
- **D2 现状属实**：`lua/pide/keys.lua:20-84` 当前 11 项，`r` 为 Comment Dock、`l` 为 Thread Nav，无 `d`。

### 4.3 严重问题

1. **不变量与现状冲突且无修复任务**：不变量 #3 要求渲染路径不执行同步 gh / git，而现有 tabline 链路已违反（见 3.2）。计划没有"workspace git 状态缓存 + 事件驱动刷新"任务，P3-4a 反而要向 tabline 追加 PR 徽章。
2. **配置注入链路缺失**：计划新增 `workspace.settled_idle_days` 与 `pr.watch_interval_ms` / `pr.media_uploader`，但 `lua/pide/config.lua` 现有配置段只有 agent、keys、subagents、background、plans（`:10,17,22,36,39`），没有 `workspace` 与 `pr`；`lua/pide/init.lua:129` 注册 pr 时未调用 `pr.setup(cfg)`。不补这两处，新配置无法到达模块；`reset_all` 的清理需同步补充。
3. **comments 持久化 schema 未扩展**：P3-4b 要把远端 PR review comments 导入为本地 `[C-<id>]`（`origin = "pr_review"`、按 `pr_comment_id` 去重），但 `comments/` 中不存在 `pr_comment_id` 字段，`comments/state.lua:563` 的 `create_reviewer_finding` 硬编码 `origin = "reviewer"`，`comments/protocol.lua:154` 对 origin 有特判，`comments/store.lua:196,320` 的序列化白名单也需同步。

### 4.4 中等问题

- **队列回滚语义冲突未提**：D6 要求 `remove_queue_item` 不回填 `composer_draft`，但 `thread/queue.lua:332-370` 的 `rollback_items` 会回填（`:370` 写回 `composer_draft`），`thread/init.lua` 的 `withdraw_queue_item` 正是依赖该行为实现"撤回回填"。要做"删除不回填 / 撤回回填"两种语义必须将 rollback 参数化。
- **D3 落地顺序有坑**：`review/run_store.lua:184-196` 会先报错，因此必须"先解析 fallback、再调用 `create_review_run`"，计划未写明顺序。
- **键位迁移影响面漏项**：漏 `tests/test_plans.lua:602` 的 `assert(#keys.LEADER_ITEMS == 11)`、`tests/test_comment_dock.lua:51` 的 `keys.dispatch_key("r")`、`lua/pide/keys.lua:1` 的 "11-entry" 头部注释与 `lua/pide/ui/nav.lua:1` 的 `<leader>al` 注释。
- **继续向超载模块追加 API**：计划要求不要把阶段三逻辑堆入 `review/session.lua`、`thread/runtime.lua`、`ui/views.lua`、`pr/init.lua`，但 P3-3a / P3-3b 要向 1932 行的 `thread/init.lua` 增加 6 个公开函数。建议拆出 `thread/queue_ops.lua` 与 `thread/manage.lua`。
- **Workspace Settled 落地细节**：`workspace/lifecycle.lua:44-51` 的持久化字段无 version 字段，新增 `settled*` / `last_activity_at` 需要显式的旧文件默认值策略；恢复路径不会自动带上新字段；`workspace/lock.lua` 是进程级单写者锁而非写并发锁，`persist_meta` 为读-改-写，Settled 字段必须并入同一函数；活动信号中的 `BufWritePost` 目前没有 workspace 钩子（仅 `workspace/buffer_guard.lua:126`），需新增。
- **PR 域遗漏**：`pr/body.lua:63-71` 强制 media 使用 workspace 相对路径，插入 HTTPS 外链需扩展 normalize（与 P3-4c media 冲突）；`pr/preview.lua` 的单活动编辑态被 create 与 update 共用，`:PideSend` 路由需区分 PR / Review / Extension 三种编辑器；tabline 侧需新增 badge provider 注入点与 reset 清理；`lua/pide/health.lua` 没有 gh / PR / 新配置检查项。

### 4.5 低问题

- **测试计划高估 mock 缺口**：`tests/mock_pi.py` 已支持 `NEEDS_INPUT`（`:776`）、`UI_DIALOG`（`:820`）、`clear_queue`（`:1333`）、`extension_ui_response`（`:1379`）。真正需要对齐的是字段名（mock 使用 `default`，计划写 `prefill`），对应计划自身的风险 #2。
- **现状描述不准**：断层清单暗示 transport 已解析入站 `extension_ui_request`，实际 `lua/pide/transport_pi.lua:455-498` 只做出站 `extension_ui_response` 校验与发送，入站分派位于 `thread/runtime.lua` 与 `subagents/native.lua`。不影响结论，但会影响 P3-2a 的改动范围判断。

---

## 5. 建议处理顺序

### P0（先修，再冻结规格）

1. tabline 渲染去同步 git：workspace git 状态缓存 + 事件驱动刷新。这是阶段三不变量 #3 的地基，不修则 P3-4a 会在错误地基上叠加。
2. review run 崩溃恢复归一（`running` → `failed` / `interrupted`），并保证可重跑与增量复审入口可用。
3. 修复 `doc/ui.html` 三处：补 `r` / `p` 分支、修正 Shelf 焦点、为两个 `simulate*` 函数提供触发入口。
4. 阶段三计划补配置注入链路（`config.lua` 新增段、`init.lua` 调用 `pr.setup`、reset 清理）与 comments schema 扩展（`pr_comment_id`、`origin` 特判、序列化白名单）。

### P1（阶段三开工前）

5. 阶段三计划补齐：queue rollback 参数化、fallback 先于 `create_review_run` 的顺序、`tests/test_plans.lua:602` 与 `tests/test_comment_dock.lua:51` 断言、`thread/init.lua` 拆分。
6. 修正 L4 门禁豁免与 AGENTS.md 表述；将动态 require 纳入门禁，或将 `tests/test_subagents.lua:891,901` 改为白名单。
7. CI 增加 `make check`。

### P2（文档与需求）

8. PRD 补充非功能需求与硬上限数值、明确 Remote Project 归属、为 §5.3 / §8.3 / §9 / §11.3 补验收条目、修正 §12.6 键位口径。
9. P3-1a 落地时同步 `README.md`、`doc/pide.txt` 键位，以及 `lua/pide/keys.lua` 与 `lua/pide/ui/nav.lua` 的头部注释。
