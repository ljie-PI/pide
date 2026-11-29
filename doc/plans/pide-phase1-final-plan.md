# pide 阶段一最终实现方案：核心协同闭环

- 类型：临时实现计划，不是长期规格。
- 依据：`doc/prd.md`（§1.4 阶段一、§5、§6、§8.4、§14、§16）、`doc/plans/pide-phased-implementation.md`、`doc/plans/neovim-implementation-guide.md`；`neovim-ui-implementation.md` 的内容已并入本文 §3。
- 交互以最新 `doc/prd.md` §14 与 `doc/ui.html` 为准；旧实现指南仅复用其数据模型与 Neovim 0.12 API 注意事项，不沿用其旧交互（Space ai/av、virt_lines 常驻正文、Shelf 评论架、AI 提问、Workspace 选择器等）。

## 0. 范围（对齐 PRD §1.4）

**交付**：
- Pi 后端（发送、流式、Stop、Follow-up、恢复）。
- Default 与 Managed Workspace。
- 双 Buffer Thread：transcript + composer、独立模型/thinking、队列与撤回、隐藏不终止。
- 普通文件及 uncommitted Diff Comments：草稿、跨文件/跨 Diff 分批投递、重定位、右侧 Dock、浮窗查看/编辑、Resolved/Reopen/Dismissed。
- 基础 Diff 与验证证据。
- 当前节点 Fork。
- 同一 Project 内 Handoff Merge。

**本阶段不做**：ACP 与其他后端、Spec Graph、Settled、完整 PR 生命周期、通用 Extension UI、完整 Skills 体系、Common-prefix/混合来源 Merge、子代理与系统回传、Shared Plans 与 plan doc 强制生成、独立 reviewer 与修复循环、External/Scratch Workspace 完整生命周期。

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
- `pide/agent.lua`（复用现有）：Pi 进程与传输，`vim.system()` 结构化 JSON-lines / RPC，不新建第二套引擎。

核心数据结构（Lua，字段名可调整）：

```lua
Workspace = { id, kind = "default"|"managed", root, base_ref, active }
Thread = {
  id, wsId, title, status,             -- idle | running | needs_input | unread
  parent_id, parent_ids, fork_entry_id, entry_lineage, origin,
  messages, queue = { steering = {}, follow_up = {}, system = {} },
  composer_draft, composer_refs, plan,
  backend_session_id,                  -- 首次发送 prompt 时物化，避免空 session
  tbuf, cbuf,                          -- pide://thread/<id>、pide://composer/<id>
}
Comment = {
  id, workspace_id, file, source_type,  -- file | diff（plan 属阶段二）
  side, base_ref, range, quote, hash, snapshot,
  anchor,                              -- anchored | moved | outdated
  persisted,                           -- draft | sent | dismissed
  confirmation,                        -- nil | pending | resolved
  selected, target_thread_id, reply_summary, reply_links, revisions,
}
QueueItem = { id, lane, text, refs, commentIds, dedupe_key }
```

**持久化**：每 Workspace 使用 `.pide/`（comments、threads 索引、plans、artifacts）；写入用 tmp + rename 原子替换并带异常恢复；Git 仓库与独立 worktree 通过 `git rev-parse --git-path info/exclude` 本地忽略 `.pide/`，不污染 `git status`。

## 3. UI 实现规范（合并自 neovim-ui-implementation.md）

### 3.1 Buffer 模型（核心，对应 PRD §2、§5）

- 每个 Thread 一对命名 buffer：`pide://thread/<id>`（只读 Markdown transcript）与 `pide://composer/<id>`（普通可编辑），均为 **listed scratch buffer**（`buftype=nofile`、`bufhidden=hide`、`swapfile=false`）。全局注册表 `threads[id] = { tbuf, cbuf, wsId, status, chat, queue, plan, model, thinking }`。
- 页签是自定义数据结构（`{ kind = "thread", threadId }`），不是原生 Tabpage；只有 Workspace 用原生 Tabpage（`:tcd`）隔离。
- 打开（`<Space>aa`）：find-or-create 该 Thread 的页签；已存在则直接切换。
- 切换（`activateTab(idx)`）：先关闭浮窗 → 保存旧页签 `centerMode` → 设置 `activeThreadId` / `centerMode` → `nvim_win_set_buf`。Thread 内容、composer 草稿、光标位置因 buffer 常驻而自然保留。
- Workspace 上下文 `activeWsId()`：文件页签取自身 `wsId`；Thread 页签取最近文件页签的 `wsId`（评论/文件上下文不错乱）。
- Merge 结果同样以新 Thread Buffer 页签打开；`pide://merge` 为向导 scratch buffer。

### 3.2 窗口与渲染

- 主区域上 transcript 下 composer：均 `winfixbuf = true`，composer 加 `winfixheight`；transcript `number` + `cursorline` 原生开启；composer 行号 gutter 随草稿行数。
- transcript 具备普通文件 buffer 行为：`j/k` 移动、`v` Visual、Esc（buffer-local 映射）。
- 流式更新：**只追加/替换尾部**（`nvim_buf_set_lines` 尾部范围），不全量重写；30–60ms 节流合并 token 批次；Treesitter 增量解析。长 transcript 用"最近 N 行懒加载 + 向上滚动 prepend 历史 + 必要时关闭该 buffer 的 TS 高亮/折叠降级"。
- 评论锚点只用 extmark 装饰（`sign_text`、`line_hl_group`、下划线），**不承载评论正文**。
- Dock 为只读 buffer：每条评论连续数行，选中用 extmark `line_hl_group` 对整条多行统一高亮；截断摘要在生成时截断，不依赖 UI 层省略号。

### 3.3 浮窗（查看与编辑统一）

- 查看（`comment_view`）：`nvim_open_win`（`relative = "cursor"` 或 `"win"` 计算评论行下方位置），`style = "minimal"`、`border = "single"`；展示原文快照、完整正文、回复；底部一行短提示（`e 编辑 · Esc 关闭`）。
- 编辑：同一浮窗机制，多行 scratch buffer；`^Enter` 保存、`Esc` 放弃；不区分单行/多行两种编辑器。
- 选择器（发送目标、模型等）：居中浮窗，`Enter 确认 · Esc 关闭`。
- 关闭时机：Esc/q、切换页签（`activateTab` 清空 overlay）、保存后回到查看浮窗。
- 长文本：浮窗宽度限窗口约 70%，内部 `wrap`，彻底回避 virt_lines 右对齐与 soft wrap 破版问题。

### 3.4 键位

- `<leader>a` 前缀仅 9 个：`c` 评论、`a` 打开Thread、`s/S` 发送/Steer、`r` 评论栏、`l` 左导航、`q` Queue、`t` Thread Tree、`m` Merge、`M` 模型。
- Dock 本地键：`j/k` 移动、`Space` 勾选、`e` 编辑、`T` 发送目标、`t` 查看所属 Thread、`s/S` 投递、`Enter` 定位展开、`r/R` Resolved/Reopen、`d` 清理、`q` 收起。
- Thread Buffer 本地键：`Tab` 切换 Thread、`j/k`、`v`、Esc、`i` 进 composer。
- which-key 式引导：`armLeaderSeq` / `resetLeaderSeq` 状态机，**无超时**；执行完整序列、序列不匹配或 Esc 才消失。
- 发送键可配置，默认 Ctrl+Enter（先检测 kitty keyboard protocol / modifyOtherKeys 支持），并提供 `:PideSend` Ex 命令兜底；不使用 Cmd、不使用 Ctrl+S（XOFF）。

### 3.5 状态与持久化

- 运行期：Lua 表 + 已加载 buffer；隐藏窗口不销毁 Thread、子代理或后台命令。
- 重启：从 Pi session 与 `.pide/` 元数据重建 buffer 并重渲染 transcript；评论从持久记录恢复锚点（快照/hash/quote 重定位）。

## 4. 功能实现要点

### 3.1 Workspace（Default / Managed）

- Default 必须由用户显式使用；Managed 走统一创建流程（base ref、显示名、初始 prompt），创建独立 git worktree + branch。
- 展示 branch、base、未提交变更与活跃任务状态；并行写操作默认隔离到 Managed。
- 本阶段不做 External/Scratch/Settled 生命周期。

### 3.2 Thread 与 Composer

- 上方只读 Markdown transcript（行号、cursorline、`j/k`/`v`/Esc），下方固定高度可编辑 composer（行号 gutter）。
- 发送/流式/Stop/Follow-up/恢复（先全量后增量）；运行中默认 Follow-up，显式 `S` 才 Steer。
- 撤回未消费排队项：统一回滚文字、引用并将关联未消费评论退回 `draft`；`queue.system` 独立保留（本阶段仅预留数据结构）。
- 模型与 thinking level 按 Thread 隔离；隐藏窗口或切换页签不终止 Thread；刷新 Neovim 后先读持久历史再接实时事件。
- 流式只写尾部 + 30–60ms 节流；长 transcript 用最近 N 行懒加载与 TS 降级，切换页签不重渲染。

### 3.3 Comments（本阶段核心）

- 创建：普通文件与 Diff 的 Base/Modified 两侧，`<Space>ac` 打开锚定在评论行附近的多行编辑浮窗；有草稿载入编辑，无草稿新建；代码只保留下划线与行号标记，不用 virt_lines 展示正文。
- 草稿与分批投递：跨文件/跨 Diff 勾选任意子集，`N = 0` 禁发；目标为当前/已有/新建 Thread，不切换活跃 Thread、不抢焦点；头部显示发送目标（`T` 切换）与勾选数。
- 发送上下文：按 `[C-<id>]` 块组织路径、最新行范围、片段、side/base_ref、anchor 状态与处理目标；空闲立即执行，运行中默认 Follow-up。
- 回复与状态：回复进入**待确认**（批次回复不自动视为逐条已解决）；`r` Resolved（折叠保留）、`R` Reopen（回到待确认）、`d` dismissed（清理锚点与列表项，不影响 Thread 历史）。
- 查看与编辑统一浮窗：定位（`Enter`）后在评论行附近浮窗展示全文，`e` 编辑、`Esc` 关闭、切换页签自动关闭；已发送评论再编辑保留原始记录（修订或所属 Thread 后续讨论）。
- 重定位：`vim.text.diff()`（0.12 已改名，注意）+ quote/hash 唯一匹配，失败标 `outdated`；发送前重算定位。

### 3.4 Diff 与验证证据

- `:PideReview` 加载 uncommitted diff，复用 0.12 原生 `'diffopt'`（`indent-heuristic`、`inline:char`）；Base 侧评论定位自动进入 Diff 并切到 Base 侧。
- 验证证据（测试命令、运行输出、文件状态、diff）留在 Thread 消息与记录中，可引用到评论回复；不设置无数据支撑的"已验证"徽章；Thread 运行态用 0.12 原生 `'busy'` 与进度事件指示。

### 3.5 Fork（仅当前节点）

- 仅支持从当前节点显式 Fork（任意历史节点 Fork 属阶段二）；记录真实 `parent_id` 与 `fork_entry_id`、`entry_lineage`；源 Thread 不变，子 Thread 拥有独立消息、队列与运行状态。

### 3.6 Handoff Merge

- 至少两个同 Project 来源；同一 Workspace 直接在其中创建合并 Thread，跨 Workspace 必须选现有 target 或当场新建 Managed Workspace；可配置 backend、模型与 thinking。
- 生成结构化 handoff 摘要：共同目标、各来源结论、决策、证据、未解决项、冲突与 artifacts 链接；**不伪造公共前缀**（本阶段不做真实祖先识别，属阶段二）。
- 新 Thread 记录全部来源、策略（handoff）、纳入/排除内容、未解决冲突与假设、证据链接、target Workspace 与配置；只整理上下文，不合并或移动来源代码。

## 5. 分步里程碑

| 里程碑 | 内容 | 验收要点 |
| --- | --- | --- |
| M0 | §1 四项前置验证 | Pi 重连对账通过；Host 清理策略明确；发送键与重定位边界有结论 |
| M1 | Workspace + 持久化 + Thread 基础 | Default/Managed 创建切换；`.pide/` 原子写与 exclude；发送/流式/Stop/Follow-up/恢复 |
| M2 | 双 Buffer UI + 页签 + 左导航 | 文件与 Thread 页签平级切换不丢状态；左导航 Threads（标题+workspace+状态） |
| M3 | Comments 全链路 | 草稿、分批投递、回复待确认、Resolved/Reopen/Dismissed、浮窗查看/编辑 |
| M4 | Diff + 重定位 | Base/Modified 定位切侧；quote/hash 重定位与 outdated |
| M5 | Fork + Handoff Merge | Fork 记录谱系；同/跨 Workspace Merge、<2 来源与跨 Project 阻止、来源历史与代码不变 |
| M6 | 阶段一总验收 | §5 验证方式全部通过 |

## 6. 验证方式

- **Headless nvim 脚本**（沿用 `tests/minimal_init.lua` 模式）覆盖可脱离 UI 的动作：`open_thread`、`create_comment`、`send_comments`、`fork_thread`、`merge_threads`、`pop_view`；`make test` / `make check` 保持通过。
- **真实 Neovim TUI**：对照 `doc/ui.html` 跑闭环 1–3，确认 extmark、浮窗位置、焦点与页签状态，而非仅状态函数正确。
- **真实 Pi Agent 端到端**：分批评论→回复→待确认→Resolved/Reopen；Fork→handoff merge 后新 Thread 继续实施。
- **性能**：长 transcript 切换与流式更新（确认增量不重渲、节流生效）。

阶段一验收清单（与 PRD §16 及 `pide-phased-implementation.md` §1.7 对齐）：

- [ ] Thread 模型与队列隔离、隐藏/重开恢复；
- [ ] Managed Workspace 隔离和脏 buffer 保护（不覆盖未保存修改）；
- [ ] 跨文件评论草稿、不同批次投递、完整上下文与重复发送去重；
- [ ] Dock 移动不跳转、`Enter` 定位浮窗展示全文、多行编辑不截断；
- [ ] Agent 回复进入待确认，Resolved 折叠、Reopen 恢复、Dismissed 清理；
- [ ] 同 Workspace / 跨 Workspace / 新 Managed Workspace 的 Handoff Merge；
- [ ] 少于两个来源和跨 Project 来源被阻止；
- [ ] Merge 后来源历史与代码均未变化。

## 7. 风险与边界

- **多客户端写入**：本阶段限制单写者，不做多客户端对账。
- **终端键位兼容**：Ctrl+Enter 需检测终端增强键盘协议，不支持时走可配置键位或 `:PideSend`。
- **长内容展示**：评论全文一律浮窗（内部 wrap），virt_lines 仅作锚点，避免对齐与 soft wrap 破版。
- **不做旧交互兼容**：不以 Space ai/av、virt_lines 常驻、Shelf 评论架、AI 提问、Workspace 选择器为需求来源；若旧文档与此冲突，以本方案为准。
