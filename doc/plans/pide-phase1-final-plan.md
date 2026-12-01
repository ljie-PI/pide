# pide 阶段一最终实现方案：核心协同闭环

- 类型：阶段一实施基线与 GitHub Issues 索引（具体可执行任务已拆分为 Epic #11 及子任务 #12–#25）。
- 规范主依据：`doc/prd.md`（§1.4 阶段一、§4–§8、§14–§16，经 #10 更新）与 `doc/ui.html`（经 #10 清理过期残留并标注 `[Phase 2]` 扩展项）。
- 彻底移除旧终端架构：移除仓库现有的 `:Pide`、`:PideAsk`、`:PideSendSelection`、`:PideClose` 与 `termopen` 实现，不沿用旧交互（`<Space>ai`/`av`、`virt_lines` 常驻正文、Shelf 评论架、Workspace 选择器等），全部按阶段一新模型重建。

## 0. 范围（对齐 PRD §1.4）

**交付**：
- Pi 后端（`vim.system()` JSON-lines/RPC：发送、流式、Stop、Follow-up、显式 Steer、Interrupt、手动 Compact、四路径统一队列回滚、恢复）。
- Default 与 Managed Workspace（独立 worktree + branch、Workspace ↔ 原生 Tabpage `:tcd`、`.pide/` 原子写与 `info/exclude` 忽略、三条脏 buffer `[+]` 保护规则）。
- 双 Buffer Thread：transcript + composer、独立模型/thinking（`<Space>aM`）、单 `tabline` 双层导航、左导航 `<Space>al`、Queue Shelf `<Space>aq`、代码区选区快问 `<Space>as/S`、winbar `⋯` 菜单、隐藏不终止、500/2000/5000 行长 transcript 降级。
- 普通文件及 uncommitted Diff 的 **`[C-<id>]` 多轮对话 Comments**：已发消息不可修改、草稿与追问跨文件/跨 Diff 分批投递、按 `[C-<id>]` 拆解回复（+ Turn 摘要兜底）、右侧 Dock（`Enter` 定位弹多轮浮窗、`t` 开所属 Thread）、Resolved（折叠保留且后续绝不再发送）/Reopen/Dismissed、重定位与 `outdated`。
- 基础 uncommitted Diff（`:PideReview`，宽屏三栏 / 窄屏 `< 78` 列单栏）与验证证据。
- 当前节点 Fork 与精简 Thread Tree（`<Space>at`）。
- 同一 Project 内 Handoff Merge（`<Space>am`，Pi 生成摘要初稿 + 模板失败降级 + 新 Thread 初始 `idle`）。

**本阶段不做（仅保留必要数据结构扩展槽位）**：ACP 与其他后端、Spec Graph、Settled、完整 PR 生命周期、通用 Extension UI、完整 Skills 体系、Common-prefix/混合来源 Merge、指定历史节点 Fork、Skill 拆分与子代理/系统结果回传（仅预留 `queue.system` 字段）、Shared Plans 与 `.pide/plans/` plan doc 生成/Plan Review（仅预留 `plan` 字段）、独立 reviewer 与修复循环、External/Scratch Workspace 完整生命周期。

## 1. 技术前置验证（开工前完成）

1. **Pi 接入与重连**：验证发送、流式事件、停止、Follow-up、持久历史与恢复；先全量读取再接入增量，处理重复事件与空洞；确认 Fork、Clone、session tree、lineage 的真实 API 边界，Common-prefix Merge 不在验证完成前承诺实现方式。
2. **Host 生命周期**：逻辑 host 定为 **Neovim 进程内 Lua 层**（不独立进程、不新建 Agent 引擎）；明确隐藏窗口、重载 UI、Neovim 重启、异常断开时的运行态与清理策略；本阶段采用单写者，不支持多客户端并发写入。
3. **终端输入**：验证发送键在本地、SSH、常见终端的行为；Insert 模式 Enter 换行；发送键可配置并提供 `:PideSend` Ex 命令兜底（Ctrl+Enter 依赖 kitty keyboard protocol / modifyOtherKeys，不使用 Cmd、不使用 Ctrl+S）。
4. **Comment 重定位**：覆盖普通文件、未保存 buffer、uncommitted Diff 新旧侧、重复 quote、文件删除、外部修改；模糊匹配采取保守策略，不猜测锚点。

## 2. 架构与数据模型

**逻辑 host = Neovim 内 Lua 层，Pi 负责 Agent/session。** UI 刷新不是状态事实来源；重连后从持久状态与后端全量状态对账。

模块（职责与 UI 规范对应关系见 §3）：

- `pide/buffers.lua` / `pide/views.lua` / `pide/tabline.lua`：listed scratch buffer、页签模型与切换（`activateTab`）、`activeWsId()` 兜底。
- `pide/thread.lua`：Thread 生命周期、队列、composer、流式更新与恢复。
- `pide/comments.lua`：评论数据、Dock、定位、浮窗查看/编辑、分批投递与回滚。
- `pide/workspace.lua`：Default/Managed 创建与切换、`.pide/` 持久化。
- `pide/merge.lua`：Handoff Merge。
- `pide/nav.lua` / `pide/keys.lua` / `pide/floats.lua`：左导航、leader 键位与引导、浮窗机制。
- `pide/agent.lua`（重写替换旧 `termopen` 实现）：Pi 进程与传输，`vim.system()` 结构化 JSON-lines / RPC，不维护第二套终端引擎。

核心数据结构（Lua，字段名可调整）：

```lua
Workspace = { id, project_id, kind = "default"|"managed", name, root, branch, base_ref, tabpage, active }
Thread = {
  id, ws_id, project_id, title, status, -- idle | running | needs_input | unread | interrupted | failed
  parent_id, parent_ids, fork_entry_id, entry_lineage, origin,
  model, thinking,
  messages, queue = { steering = {}, follow_up = {}, system = {} },
  composer_draft, composer_refs, plan,
  backend_session_id,                   -- 首次发送 prompt 时物化，避免空 session
  tbuf, cbuf,                           -- pide://thread/<id>、pide://composer/<id>
}
Comment = {
  id, workspace_id, file, source_type,  -- file | diff（plan 属阶段二）
  side, base_ref, range, orig_range, quote, hash, snapshot,
  anchor,                               -- anchored | moved | outdated
  persisted,                            -- draft | sent | dismissed
  confirmation,                         -- nil | pending | resolved
  messages,                             -- 追加式 { { role = "user"|"agent", text, turn_ref, ts } }，已发不可修改
  draft_follow_up,                      -- 未发送追问草稿（已发且未 resolved 评论追加 user message 暂存）
  selected, target_thread_id, target_label,
}
QueueItem = { id, lane, text, refs, comment_ids, comment_dispatches, dedupe_key }
```

**持久化**：每 Workspace 使用 `.pide/`（comments、threads 索引、plans、artifacts）；写入用 tmp + rename 原子替换并带异常恢复；Git 仓库与独立 worktree 通过 `git rev-parse --git-path info/exclude` 本地忽略 `.pide/`，不污染 `git status`。

## 3. UI 实现规范（合并自 neovim-ui-implementation.md）

### 3.1 Buffer 模型（核心，对应 PRD §2、§5）

- 每个 Thread 一对命名 buffer：`pide://thread/<id>`（只读 Markdown transcript）与 `pide://composer/<id>`（普通可编辑），均为 **listed scratch buffer**（`buftype=nofile`、`bufhidden=hide`、`swapfile=false`）。全局注册表 `threads[id] = { tbuf, cbuf, wsId, status, chat, queue, plan, model, thinking }`。
- 页签是每 Workspace 独立的自定义数据结构（文件、`{ kind = "thread", thread_id }` 等平级并列），不是原生 Tabpage；只有 Workspace 用原生 Tabpage（`:tcd`）隔离。Neovim 单 `tabline` 左侧展示当前 Workspace 内平级 buffer 页签，右侧展示当前 Workspace/branch 与多 Tabpage 指示；跨 Workspace 沿用原生 `gt`/`gT`（不覆盖 `gt`）。
- 打开（`<Space>aa`）：find-or-create 该 Thread 的页签；已存在则直接切换。Thread Buffer 不绑定 `q` 返回，切回文件页签即返回代码（仅 Thread Tree 与 Merge 使用 `q` 栈式返回）。
- 切换（`activateTab(idx)`）：先关闭浮窗 → 保存旧页签 `centerMode` → 设置 `activeThreadId` / `centerMode` → `nvim_win_set_buf`。Thread 内容、composer 草稿、光标位置因 buffer 常驻而自然保留。
- Workspace 上下文 `activeWsId()`：文件页签取自身 `wsId`；Thread 页签取最近文件页签的 `wsId`（评论/文件上下文不错乱）。
- Merge 结果同样以新 Thread Buffer 页签打开；`pide://merge` 为向导 scratch buffer。

### 3.2 窗口与渲染

- 主区域上 transcript 下 composer：均 `winfixbuf = true`，composer 加 `winfixheight`；transcript `number` + `cursorline` 原生开启；composer 行号 gutter 随草稿行数。
- transcript 具备普通文件 buffer 行为：`j/k` 移动、`v` Visual、Esc（buffer-local 映射）。
- 流式更新：**只追加/替换尾部**（`nvim_buf_set_lines` 尾部范围），不全量重写；30–60ms 节流合并 token 批次；Treesitter 增量解析。长 transcript 默认懒加载最近 **500 行**（向上滚动按块 prepend 历史），超过 **2,000 行**自动关闭该 transcript buffer 的 TS 高亮/折叠降级。
- 评论锚点只用 extmark 装饰（`sign_text`、`line_hl_group`、下划线），**不承载评论正文**。
- Dock 为只读 buffer：每条评论连续数行，选中用 extmark `line_hl_group` 对整条多行统一高亮；截断摘要在生成时截断，不依赖 UI 层省略号。

### 3.3 浮窗（查看与编辑统一）

- 查看（`comment_view`）：`nvim_open_win`（`relative = "cursor"` 或 `"win"` 计算评论行下方位置），`style = "minimal"`、`border = "single"`；展示原文快照与按 `[C-<id>]` 追踪的完整多轮「用户 / Agent」对话（含待发追问预览）；底部一行短提示（如 `e 编辑/追问 · r Resolved · t 查看 Thread · Esc 关闭`）。
- 编辑/追问：同一浮窗机制，多行 scratch buffer（不区分单行/多行两种编辑器）；已发送的历史 `messages[]` 只读不可修改，追加追问时上半区展示只读历史、下方输入新的 `user` message；`^Enter` 保存（追问存为待发追问草稿并自动勾选）、`Esc` 放弃。
- 选择器（发送目标 `T`、模型/thinking `<Space>aM` 等）：居中浮窗，`Enter 确认 · Esc 关闭`；选区快问（`<Space>as`/`S`）：锚定输入浮窗，发送后焦点留在代码区。
- 关闭时机：Esc/q、切换页签（`activateTab` 清空 overlay）、保存后回到查看浮窗。
- 长文本：浮窗宽度限窗口约 70%，内部 `wrap`，彻底回避 virt_lines 右对齐与 soft wrap 破版问题。

### 3.4 键位

- `<leader>a` 前缀仅 9 个：`c` 评论、`a` 打开 Thread、`s/S` 选区快问（Follow-up / Steer）、`r` 评论栏、`l` 左导航、`q` Queue Shelf、`t` Thread Tree、`m` Merge、`M` 模型。
- Dock 本地键：`j/k` 移动、`Space` 勾选待发、`e` 编辑草稿/追加追问、`T` 发送目标、`t` 查看所属 Thread、`s/S` 投递、`Enter` 定位原文件弹多轮对话浮窗、`r/R` Resolved/Reopen、`d` 清理、`q` 收起。
- Thread Buffer 本地键：`Tab`/`<S-Tab>` 切换 Thread、`j/k`、`v`、Esc、`i` 进 composer、`n` 新建、`f` Fork、`m` Merge、`r` 撤回队首、`1/2` 评论栏（不绑 `q`，切页签即返回代码）。
- which-key 式引导：`armLeaderSeq` / `resetLeaderSeq` 状态机，**无超时**；执行完整序列、序列不匹配或 Esc 才消失。
- 发送键可配置，默认 Ctrl+Enter（先检测 kitty keyboard protocol / modifyOtherKeys 支持），并提供 `:PideSend` Ex 命令兜底；不使用 Cmd、不使用 Ctrl+S（XOFF）。

### 3.5 状态与持久化

- 运行期：Lua 表 + 已加载 buffer；隐藏窗口不销毁 Thread、子代理或后台命令。
- 重启：从 Pi session 与 `.pide/` 元数据重建 buffer 并重渲染 transcript；评论从持久记录恢复锚点（快照/hash/quote 重定位）。

## 4. 功能实现要点

### 4.1 Workspace（Default / Managed）与脏 Buffer `[+]` 保护

- Default 必须由用户显式使用；Managed 走统一创建流程（base ref、显示名、初始 prompt），创建独立 git worktree + branch；通过 `git rev-parse --git-common-dir` 识别同一 Project。
- 展示 branch、base、未提交变更与活跃任务状态；并行写操作默认隔离到 Managed。
- 脏 Buffer `[+]` 保护三条确定性规则：
  1. Dock `Enter` 跳原文：复用已打开的目标文件窗口（不 reload）；若当前编辑窗为另一份 `[+]` 脏文件，绝不替换该窗，改用已有窗或 `split` 打开；
  2. Workspace 切换：通过独立原生 Tabpage (`:tcd`) 隔离，原 Tabpage 内 `[+]` buffer 原样保留；
  3. Agent/外部修改文件刷新：干净 buffer 自动 `:checktime` 刷新；`[+]` 脏 buffer **绝不静默覆盖**，保持原内容并给出明确冲突通知。
- 本阶段不做 External/Scratch/Settled 生命周期。

### 4.2 Thread 与 Composer

- 上方只读 Markdown transcript（行号、cursorline、`j/k`/`v`/Esc/`i`/`Tab`/`n`/`r`，不绑 `q`），下方固定高度可编辑 composer（行号 gutter）；单行 `winbar` 含 `%@` 段与 `⋯` 菜单（聚合新建/Fork/Merge/Steer/Interrupt/Compact/Tree/模型）。
- 发送/流式/Stop/Follow-up/显式 Steer/Interrupt/手动 Compact/恢复（先全量后增量）；运行中默认 Follow-up，显式 `S` 才 Steer。
- 代码区选区快问（`<Space>as`/`S`）：弹出 `selection_ask` 浮窗，附带 `file:start-end`（或 `Base:...`）发往当前活跃 Thread，默认 Follow-up、`S` 走 Steer，焦点严格留在代码区。
- 底部 Queue Shelf（`<Space>aq`）：仅展示当前 Thread 的 `steering`/`follow_up` 队列并支持 `r` 撤回（不设假诊断页）。
- **四路径统一队列回滚管线**（`撤回 / Stop / Interrupt / 手动 Compact`）：统一合并回填未消费文字、去重保留引用，并将首次发送的未消费评论退回 `draft`、已发送评论的未消费追问仅退回 `draft_follow_up`（保留既有已发 `messages[]`）；`queue.system` 独立保留（本阶段仅预留数据结构）。
- 模型与 thinking level 按 Thread 隔离（`<Space>aM` 居中选择器）；隐藏窗口或切换页签不终止 Thread；刷新 Neovim 后先读持久与 Pi 全量历史再接实时事件。
- 流式只写尾部 + 30–60ms 节流；长 transcript 默认懒加载最近 500 行（向上滚动 prepend）、超过 2,000 行自动关闭 TS 高亮/折叠降级，切换页签不重渲染。

### 4.3 Comments（`[C-<id>]` 多轮对话，本阶段核心）

- 创建与查看：普通文件与 Diff 的 Base/Modified 两侧，`<Space>ac` 打开锚定在评论行附近的统一浮窗；无评论新建 `draft`，有草稿/待发追问草稿直接编辑，有已发未 Resolved 评论打开多轮对话浮窗（`e` 追加新的 `user` message 存为追问草稿并自动勾选），已 Resolved 评论只读展示并提示需先 `R` Reopen；代码只保留下划线与行号标记，绝不用 `virt_lines` 展示正文。
- **已发送消息不可修改**：新建 `draft` 与未发送的 `draft_follow_up` 可直接编辑；一旦发送，所有已发 `user`/`agent` 消息严格不可修改。
- 草稿与追问分批投递：跨文件/跨 Diff 勾选任意可发子集（新建 `draft` 或带 `draft_follow_up` 的未 Resolved 评论），`N = 0` 禁发；目标为当前/已有/新建 Thread，不切换活跃 Thread、不抢焦点；头部显示发送目标（`T` 切换）与勾选数；**更早标记 `Resolved`（及 `dismissed`）的评论在后续 Thread 问答与批量投递中绝不再发送**。
- 发送上下文：按 `[C-<id>]` 块组织路径、最新行范围、片段、side/base_ref、anchor 状态与本轮待发 user 消息，并明确要求 Agent 按 `[C-<id>]` 分段回复（发往原所属 Thread 的追问不重复灌入历史）；空闲立即执行，运行中默认 Follow-up，显式 `S` 才 Steer。
- 回复拆解与状态：Turn 完成后优先按 `[C-<id>]` 解析拆解回复并 **append** 为各评论的 `agent` message（未分段时用 Turn 简短摘要 + Thread 链接兜底），批次一律进入**待确认**（不自动视为已解决）；Dock `Enter` 定位原文弹多轮对话浮窗、`t` 打开所属 Thread、`r` Resolved（折叠保留且后续不再发送）、`R` Reopen（回到待确认后可继续追问）、`d` dismissed（清理锚点与列表项，不影响 Thread 历史）。
- 重定位：`vim.text.diff()`（0.12 已改名）+ 标准化 quote/hash 唯一匹配，失败或重复 quote 一律保守标 `outdated` 并保留快照；发送前重算定位。

### 4.4 Diff 与验证证据

- `:PideReview` 一期默认加载当前 Workspace 的 uncommitted diff（`HEAD` vs worktree），复用 0.12 原生 `'diffopt'`（`indent-heuristic`、`inline:char`）；宽屏 `Base | Modified | Dock`（最多三栏），有效代码列宽 `< 78` 切窄屏单栏 `Base ⇄ Modified`；Base 侧评论定位自动进入 Diff 并切到 Base 侧。
- 验证证据（测试命令、运行输出、文件状态、diff）留在 Thread 消息与记录中，可引用到评论回复；不设置无数据支撑的"已验证"徽章；Thread 运行态用 0.12 原生 `'busy'` 与进度事件指示。

### 4.5 Fork（仅当前节点）与精简 Thread Tree（`<Space>at`）

- 仅支持从当前节点显式 Fork（任意历史节点 Fork 与 Skill 拆分属阶段二）；记录真实 `parent_id` 与 `fork_entry_id`、`entry_lineage`；源 Thread 不变，子 Thread 拥有独立消息、队列与运行状态。
- `<Space>at` 在主区域打开只读 `pide://tree/<id>`（`winfixbuf = true`），展示当前谱系与当前节点，支持 `p` 预览、`f` 当前节点 Fork、`m` 进入 Merge、`q` 栈式返回。

### 4.6 Handoff Merge

- 至少两个同 Project 来源（阻止 `< 2` 来源与跨 Project）；同一 Workspace 直接在其中创建合并 Thread，跨 Workspace 必须选现有 target 或当场新建 Managed Workspace；可配置新 Thread 的模型与 thinking level（Pi 后端，ACP 属阶段三）。
- Step 3 默认调用 Pi（使用选定模型）根据各来源 transcript 生成 7 段式结构化 Handoff 摘要初稿（共同目标、各来源结论、决策、证据、未解决项、冲突与假设、artifacts/来源链接），调用失败或超时自动降级为结构化模板拼装，均支持按 `e` 浮窗修订；**不伪造公共前缀**（真实祖先识别属阶段二）。
- 确认后新 Thread 记录全部来源、策略（`handoff`）、纳入/排除内容、未解决冲突与假设、证据链接、target Workspace 与配置，以 **`idle`** 状态在新的 Thread Buffer 页签打开（handoff 上下文随首次发 prompt 时物化传入 Pi，不自动盲跑首轮 Turn）；只整理上下文，不合并或移动来源代码。

## 5. 分步里程碑与可执行 GitHub Issues 索引（Epic #11）

| 里程碑 | GitHub Issue | 垂直可验收交付 | 前置阻塞 (`blocked-by`) |
| --- | --- | --- | --- |
| **Epic** | #11 | Phase 1 核心协同闭环总览与全部 14 个 sub-issues | — |
| **M0** | #15 | Pi RPC/JSON-lines 协议、流式重连对账与 Fork/Lineage 边界验证 | 无 |
| **M0** | #13 | Neovim 进程内 Host 生命周期、单写者锁与异常退出清理策略验证 | 无 |
| **M0** | #14 | 终端发送键兼容（Ctrl+Enter / modifyOtherKeys / kitty）与 `:PideSend` 兜底验证 | 无 |
| **M0** | #12 | Comment 重定位算法（`vim.text.diff` + quote/hash）6 类边界用例集 | 无 |
| **M1** | #16 | Workspace（Default / Managed worktree）、Tabpage 隔离、`.pide/` 原子写与脏 buffer 保护 | #13 |
| **M1** | #17 | 移除旧 `termopen` 架构 + Pi 传输层、Thread 生命周期、四路径队列回滚与重启恢复 | #13, #15, #16 |
| **M2** | #18 | 双 Buffer Thread 视图、单 Tabline 双层导航与 500/2000 行流式性能降级 | #14, #17 |
| **M2** | #19 | `<leader>a` 9 项键位与无超时引导、左导航、Queue Shelf、选区快问、模型选择器与 `⋯` 菜单 | #18 |
| **M3** | #20 | `[C-<id>]` 多轮 Comment 模型、extmark 锚点与统一锚定查看/追问浮窗 | #12, #16, #19 |
| **M3** | #21 | 右侧评论 Dock、跨文件分批投递、`[C-<id>]` 回复归属、Resolved 排除与双路径回滚 | #17, #20 |
| **M4** | #22 | `:PideReview` uncommitted Diff（宽屏三栏 / 窄屏 `< 78` 列单栏）与完整重定位引擎 | #12, #21 |
| **M5** | #23 | 当前节点显式 Fork 与精简 Thread Tree 视图（`<Space>at`） | #15, #19 |
| **M5** | #24 | 同 Project Handoff Merge（`pide://merge` 三步向导、Pi 摘要+模板降级、新 Thread `idle`） | #15, #16, #19, #23 |
| **M6** | #25 | Phase 1 总验收（Headless 回归、TUI 闭环 1–3、真实 Pi E2E、5000 行流式性能与文档更新） | #21, #22, #24 |

## 6. 验证方式

- **Headless nvim 脚本**（沿用 `tests/minimal_init.lua` 模式）覆盖可脱离 UI 的动作：`open_thread`、`create_comment`、`send_comments`、`fork_thread`、`merge_threads`、`pop_view` 及多轮评论/Resolved 排除/脏 buffer/重定位；`make test` / `make check` 保持通过。
- **真实 Neovim 0.12 TUI**：对照 `doc/ui.html` 跑闭环 1–3，确认 extmark、浮窗位置、焦点、单 `tabline` 页签与窄屏 Diff，而非仅状态函数正确。
- **真实 Pi Agent 端到端**：分批评论 → `[C-<id>]` 回复待确认 → 多轮追加追问再投递 → Resolved 排除 / Reopen；当前节点 Fork → Handoff Merge 后新 Thread 继续实施。
- **性能**：≥ 5,000 行 transcript + 200 chunk/s 模拟流式写入，确认尾部增量不重渲、30–60ms 节流合并、500 行懒加载与 2,000 行 TS 降级生效。

阶段一验收清单（与 PRD §16 及 #11/#25 对齐）：

- [ ] Thread 模型与队列隔离、四路径精准回滚、隐藏/重启先全量后增量恢复；
- [ ] Managed Workspace 隔离、`.pide/` 不污染 `git status` 与三条脏 buffer `[+]` 保护规则；
- [ ] 跨文件/跨 Diff 多轮 `[C-<id>]` 评论草稿与追问分批投递、去重、已发消息不可修改；
- [ ] Dock 移动不跳转、`Enter` 安全定位（含 Base 自动切侧）弹多轮对话浮窗、`t` 开所属 Thread、多行编辑不截断、无 `virt_lines` 正文；
- [ ] Agent 回复按 `[C-<id>]` 拆解 append（+ Turn 摘要兜底）进入待确认，Resolved 折叠保留且后续绝不再发送，Reopen 恢复，Dismissed 清理；
- [ ] 当前节点 Fork 保留谱系；同 Workspace / 跨 Workspace / 新 Managed Workspace 的 Handoff Merge；
- [ ] 少于两个来源和跨 Project 来源被阻止；
- [ ] Merge 后来源历史与代码均未变化。

## 7. 风险与边界

- **多客户端写入**：本阶段限制单写者，不做多客户端对账。
- **终端键位兼容**：Ctrl+Enter 需检测终端增强键盘协议，不支持时走可配置键位或 `:PideSend`。
- **长内容展示**：评论全文一律浮窗（内部 wrap），virt_lines 仅作锚点，避免对齐与 soft wrap 破版。
- **不做旧交互兼容**：不以 Space ai/av、virt_lines 常驻、Shelf 评论架、AI 提问、Workspace 选择器为需求来源；若旧文档与此冲突，以本方案为准。
