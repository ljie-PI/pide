# pide.nvim 目录重构与架构深化方案

> **状态**：工作计划定稿（基线代码 `main@44da14b`、最新计划版本对齐 GitHub Epic `#38` 及子 Issues `#39–#65`；在 `#60` 终验闭环时按 `AGENTS.md` 约定删除本文档）
> **阅读方式**：纯 Markdown + ASCII 示意图（宽度 <= 84 列，适合终端直接阅读）
> **术语约定**：沿用 `/codebase-design` 词表（`module`、`interface`、`implementation`、`depth`/`deep`/`shallow`、`seam`、`adapter`、`leverage`、`locality`）

---

## 1. 背景与核心原则

Phase 1（#16–#25）已稳定落地 52 个生产文件（18,482 行 Lua）和 13 个测试套件（11,197 行测试），
但在按里程碑增量推进的过程中，结构上出现了两类叠加摩擦：

1. **目录完全平铺**：`lua/pide/` 下 51 个 `.lua` 文件全部平铺在同级目录，只能靠文件名前缀弱分组，
   外部调用者与内部实现处于同一命名空间，容易越过 `seam` 直接耦合内部细节。
2. **部分领域 module 过浅（shallow）**：职责被拆散到多个文件后，反而通过运行时回调注入、
   共享可变大表和透传重导出粘在一起，改动一个领域概念往往需要跨 4–8 个文件来回跳转。

### 必须同时做“目录收口 + 架构深化”

单纯搬运文件不会提高 `depth`，只会徒增 `require` 路径改动；反过来，只做逻辑深化却继续
51 文件平铺，仍然无法把内部实现与外部 `interface` 在目录结构上隔离出来。本方案将两者绑定：

- **目录即 `seam`，`<domain>/init.lua` 即 `interface`**：外部只能 `require("pide.<domain>")`，
  禁止跨目录 `require("pide.<domain>.<internal>")`，并在 `tests/smoke.lua` 中加静态守卫。
- **零破坏用户入口**：Lua/Neovim 中 `require("pide.workspace")` 自动解析到
  `lua/pide/workspace/init.lua`，`README.md` 与 `doc/pide.txt` 已公开入口保持 100% 兼容。
- **严格尊重既有 ADR（ADR-0001..0005）**：
  - ADR-0001：保留 Pi JSONL RPC、`get_entries` 唯一真相源、`(session_file, entry_id)` 去重、源 session 不可变。
  - ADR-0002：保留进程内宿主、`.pide/` 单写锁、detach 进程组回收、结构写 `fsync` / 流式节流。
  - ADR-0003：保留不可变 `id` + `snapshot`、持久化 `basis`、两阶段保守重定位、解析后的 commit SHA `base_ref`。
  - ADR-0004：保留 `<C-CR>` + 无条件 `<C-x><CR>` + `:PideSend`、禁用键拦截、winbar 纯配置提示。
  - ADR-0005：不引入平台猜测分支，保留网络文件系统只读降级。

---

## 2. 现状结构诊断

### 2.1 当前代码规模分布（51 个 `lua/pide/*.lua` 平铺）

```text
lua/pide/ (51 files, 18,427 LOC)
├── 顶层与宿主 (4)   : init, health, util, process
├── Workspace (6)    : workspace, storage, lock, fs, mount, buffer_guard
├── Thread 引擎 (8)  : thread, thread_runtime, thread_store, thread_queue,
│                      thread_fork, agent, transcript, transcript_format
├── Comments 域 (10) : comments, comment_store, comment_relocate,
│                      comment_dispatch, comment_protocol, comment_anchors,
│                      comment_dock, comment_dock_format, comment_float,
│                      comment_format
├── Review 域 (4)    : review, review_layout, review_diff, review_format
├── Merge 域 (6)     : merge, merge_collect, merge_format, merge_summary,
│                      merge_wizard, merge_wizard_format
└── UI 与交互 (13)   : views, view_stack, tabline, buffers, nav, floats, keys,
                       menus, send_keys, selection_ask, thread_actions,
                       thread_tree, citations
```

### 2.2 六处真实架构摩擦（按实测 `require` 与代码证据）

| # | 位置 | 症状（以 `/codebase-design` 术语描述） | 依赖类型 | 强度 |
|---|---|---|---|---|
| 1 | `comments*` (10 文件) | 3 处运行时回调钩子（`set_inflight_checker`、`set_relocate_hook`、`set_review_opener`）+ `relocate->dispatch->comments` 域内环风险；`comment_store` 混杂通用源码/SHA 原语 | `local-substitutable` | **Strong** |
| 2 | `review*` (4 文件) | `review` / `review_layout` / `review_diff` 共同读写 19 字段可变 `PideReviewState` 袋子；`review_format` 过浅（82 行） | `in-process` | **Strong** |
| 3 | `init.lua` + `helpers.lua` | 7 次手工 `.enable()` + 23 步手写顺序 `reset_all_modules()`，全局生命周期缺组合根协调 | `local-substitutable` | **Strong** |
| 4 | `views`/`view_stack`/`tabline`/`nav` | 4 个 UI 模块重复维护 `TabClosed` 清理 + `tabline<->thread_actions` 回边 + `set_comments_winbar_provider` + `v:lua.require` 跨层回调 | `in-process` | **Worth exploring** |
| 5 | `thread*` + `agent` | `thread.lua` 暴露 28 个公开导出（含 `get_client`），`buffers`/`thread_tree` 透穿内部模块；缺 `run_ephemeral` 契约 | `ports & adapters` | **Worth exploring** |
| 6 | `merge*` (6 文件) | `merge_summary` 透传重导出 5 个 `collect`/`format` 函数，直连 `agent`/`transcript`/`citations`/`thread_store` | `ports & adapters` | **Worth exploring** |

此外，按 `main@44da14b` 全仓脚本扫描，当前共有 **三类越界/反向依赖**必须在对应阶段逐一清零：
1. **11 处下层反向 `require("pide")` 读配置**：`agent.lua:2`、`thread.lua:3`、`thread_runtime.lua:4`、`thread_fork.lua:3`、`views.lua:3`、`thread_actions.lua:4`、`comment_float.lua:6`、`merge.lua:5`、`merge_summary.lua:5`、`merge_wizard.lua:6`、`health.lua:19`（使 `init [L4] -> L1/L2/L3 -> init [L4]` 成环）。
2. **3 处下层反向依赖 L4 `keys`/`menus` + 5 处隐式 `v:lua.require` 回调**：
   - `thread_actions.lua:146` → `require("pide.menus")`（`.` 打开 `⋯` 菜单）
   - `thread_tree.lua:2,451` → `require("pide.keys")`（`m` 触发 Merge）
   - `merge_wizard.lua:3,314` → `require("pide.menus")`（读取 `THINKING_LEVELS`）
   - `views.lua:105`、`review_format.lua:33`、`tabline.lua:231,603`、`comment_dock.lua:656` 中的 `v:lua.require'pide.xxx'` 隐式 eval（含 `views` 反向 eval `pide.menus`/`pide.comment_dock`）。
3. **跨目录直连内部子模块的全量清单（含此前易漏项）**：
   - `review.lua` / `review_diff.lua` → `pide.comment_store`（通用路径/SHA/buffer 读取）与 `pide.comment_anchors`（刷新锚点）
   - `merge.lua` → `pide.thread_store`（`is_workspace_read_only`）
   - `merge_summary.lua` → `pide.agent`、`pide.transcript`（一次性无工具合成）
   - `merge_collect.lua` → `pide.citations`（提取 `file:line` 引用）
   - `buffers.lua` → `pide.transcript_format`（Markdown 与流式尾部格式化）
   - `thread_tree.lua` → `pide.thread_fork`（`resolve_fork_entry_id` 与历史节点错误常量）
   - 以及 L2–L4 对尚未收口的 `workspace`/`ui`/`comments`/`merge` 平铺子模块的调用（随各域目录收口统一归零）。

> **共享基础设施归属原则**：`lua/pide/process.lua` 零业务依赖且同时被 `lock`、`thread`、`agent` 消费，**直接保留在 L0（`pide.process`）**，不塞进 `workspace/` 制造无价值透传；`comment_store.lua` 中与评论无关的 9 个通用源码/路径/SHA/buffer 原语与纯文本引用扫描下沉至 L1 `workspace/source.lua` 并由 `pide.workspace` 导出，避免 L3 `review` 借道臃肿的 `comments` 门面读取文件。

---

## 3. 目标目录结构、跨域 DAG 与域内依赖设计

### 3.1 目标目录树

```text
pide/
├── plugin/
│   └── pide.lua                  # 极薄命令入口（仅调用 L4 / 域 init.lua）
├── lua/pide/
│   ├── init.lua                # [L4] 组合根：写 config + 编排 lifecycle + 注入动作
│   ├── keys.lua                # [L4] <leader>a 9 项入口分发与无超时引导
│   ├── menus.lua               # [L4] Model 选择器与 ⋯ 动作菜单分发
│   ├── health.lua              # [L4] :checkhealth pide（只读 config）
│   ├── config.lua              # [L0] 配置默认值与只读视图（破 L1–L3 成环）
│   ├── lifecycle.lua           # [L0] 纯启停/逆序清理注册执行器（零上层依赖）
│   ├── process.lua             # [L0] detached 进程组与僵尸探测（ADR-0002）
│   ├── util.lua                # [L0] 路径、git 执行、split/截断、notify
│   │
│   ├── workspace/              # [L1 深 module] Workspace、源码原语与脏守卫
│   │   ├── init.lua            # 对外唯一 interface（含注册表查询/buffer_context）
│   │   ├── source.lua          # [新增] 纯路径/SHA/buffer/引用原语（禁回引 init）
│   │   ├── storage.lua         # (internal) .pide/ 原子读写
│   │   ├── lock.lua            # (internal) 5 字段单写锁（用 L0 pide.process）
│   │   ├── fs.lua              # (internal) 文件系统原语
│   │   ├── mount.lua           # (internal) 本地/网络 FS 检测
│   │   └── buffer_guard.lua    # (internal) 外部刷新与脏 [+] 保护
│   │
│   ├── thread/                 # [L1 深 module] Thread 生命周期、队列与 Fork
│   │   ├── init.lua            # 对外唯一 interface（边界整理 + run_ephemeral）
│   │   ├── runtime.lua         # (internal) 流式状态机与 get_entries
│   │   ├── store.lua           # (internal) .pide/threads.json 序列化
│   │   ├── queue.lua           # (internal) 三队列路由与四路径回滚
│   │   ├── fork.lua            # (internal) 当前节点显式 Fork (pi --fork)
│   │   ├── transcript.lua      # (internal) entry 归一化与去重
│   │   ├── transcript_format.lua # (internal) 纯 Markdown/证据渲染
│   │   └── transport_pi.lua    # (internal) Pi RPC adapter（原 agent.lua）
│   │
│   ├── ui/                     # [L2 UI 基建] Tab 协调器、Tabline 与 Thread 视图
│   │   ├── init.lua            # 对外唯一 interface（转发 configure_actions + 回调入口）
│   │   ├── actions.lua         # [新增] 叶子动作表（仅依赖 L0 util，防 init<->子模块成环）
│   │   ├── tab_session.lua     # [新增] 薄 TabClosed 清理协调器 + pide:// URI
│   │   ├── tabline.lua         # (internal) 单 tabline 渲染、ws 页签与 fork_and_open
│   │   ├── views.lua           # (internal) 双 Buffer 布局与 winbar
│   │   ├── view_stack.lua      # (internal) push_view / pop_view 栈
│   │   ├── buffers.lua         # (internal) listed scratch + 500/2k 降级
│   │   ├── nav.lua             # (internal) 左导航与 Queue Shelf 面板
│   │   ├── floats.lua          # (internal) 统一 minimal 浮窗引擎
│   │   ├── send_keys.lua       # (internal) ADR-0004 发送键与禁用键校验
│   │   ├── selection_ask.lua   # (internal) <leader>as/S 选区快问
│   │   ├── thread_actions.lua  # (internal) Thread/Composer 局部键位（单向无回边）
│   │   ├── thread_tree.lua     # (internal) <leader>at Thread Tree 视图
│   │   └── citations.lua       # (internal) 光标处引用跳转（复用 workspace 原语）
│   │
│   ├── comments/               # [L2 深 module] [C-<id>] 周期、重定位与投递
│   │   ├── init.lua            # 编排与对外唯一 interface（不直接持状态/配置防环）
│   │   ├── state.lua           # [新增] 内存状态、事件、CRUD 与 open_review_comment 配置
│   │   ├── store.lua           # (internal) 纯 .pide/comments.json 序列化与快照
│   │   ├── relocate.lua        # (internal) ADR-0003 两阶段重定位引擎
│   │   ├── dispatch.lua        # (internal) 批投递、运行态与双路径回滚
│   │   ├── protocol.lua        # (internal) [C-<id>] 拼装/dedupe/解析
│   │   ├── anchors.lua         # (internal) UI adapter：sign + 下划线
│   │   ├── dock.lua            # (internal) UI adapter：右侧 Comment Dock
│   │   ├── dock_format.lua     # (internal) 纯 Dock 行渲染
│   │   ├── float.lua           # (internal) UI adapter：锚定查看/追问浮窗
│   │   └── format.lua          # (internal) 纯浮窗内容与几何裁剪
│   │
│   ├── review/                 # [L3 并列工作流] :PideReview 宽/窄 Diff 会话
│   │   ├── init.lua            # 对外唯一 interface + diffopt 域级协调
│   │   ├── session.lua         # (internal) 私有状态 + 纯布局 + winbar
│   │   └── diff.lua            # (internal) Git diff/Base/Mod/窄屏标记
│   │
│   └── merge/                  # [L3 并列工作流] Handoff Merge 与三步向导
│       ├── init.lua            # 对外唯一 interface（编排 core + wizard 防环）
│       ├── core.lua            # [新增] 校验、目标规划、预览与 merge_threads
│       ├── collect.lua         # (internal) 来源证据收集
│       ├── format.lua          # (internal) 7 段模板、prompt 与校验
│       ├── synthesizer.lua     # (internal) 合成 seam（Pi + Template）
│       ├── wizard.lua          # (internal) UI adapter：pide://merge 向导
│       └── wizard_format.lua   # (internal) 纯向导步骤渲染
│
├── doc/
│   ├── pide.txt                # Neovim :helptags 帮助文档（<=78列）
│   ├── prd.md                  # 产品需求规格（保持原路径，不做低收益搬迁）
│   ├── ui.html                 # 交互原型参考（保持原路径）
│   └── plans/                  # 临时工作计划目录（转 issue 闭环后清空）
└── tests/
    ├── helpers.lua             # 统一夹具
    ├── mock_pi.py              # 离线 Pi JSONL RPC 协议桩
    ├── smoke.lua               # 渐进式（ratchet）静态 Seam + DAG 守卫
    └── test_*.lua              # 聚焦各深 module interface 行为测试
```

### 3.2 跨域依赖方向（严格无环 4 层 DAG）

```text
L4 组合根与分发: plugin/pide.lua · pide/init.lua · keys.lua · menus.lua · health.lua
                                                 |
                       +-----------------+-----------------+
                       v                                   v
L3 并列工作流:     +-----------+                   +-----------+
                   |pide.review|                   |pide.merge |
                   +-----+-----+                   +-----+-----+
                         |                               |
                         +---------------+---------------+
                                                 |
                                                 v
L2 评论与UI:                     +---------------+
                                         | pide.comments |
                                         +-------+-------+
                                                 |
                                                 v
                                         +---------------+
                                         |    pide.ui    |
                                         +-------+-------+
                                                 |
                                                 v
L1 核心状态域:                   +---------------+
                                         |  pide.thread  |
                                         +-------+-------+
                                                 |
                                                 v
                                         +---------------+
                                         |pide.workspace |
                                         +-------+-------+
                                                 |
                                                 v
L0 宿主与底座:   +-------------------------------------------------------+
                 | pide.config / pide.lifecycle / pide.process / pide.util |
                 +-------------------------------------------------------+

说明：
  1. review 与 merge 严格并列于 L3（均无独立持久化，组合 L1+L2，彼此零依赖）。
  2. L0 pide.config 只读供 L1–L4 使用，仅由 L4 init.setup() 写入，消除 11 处回环。
  3. L0 pide.process 直接服务 workspace/lock 与 thread/*，避免经 workspace 透传。
  4. L4 init.lua 作为唯一组合根，向 L0 lifecycle 注册各域启停，并向 L2 pide.ui 一次性
     注入类型明确的 PideUiActions 表，消除全部下层对 keys/menus 的直接与 eval 依赖。
  5. 跨目录仅允许 require("pide.<domain>")，禁止 require("pide.<domain>.<subfile>")，
     且 L0–L3 禁止 require("pide") / pide.keys / pide.menus / pide.health。
```

### 3.3 全部 51 个旧文件完整迁移与共享出口映射

| 旧路径 (`lua/pide/...`) | 新路径 (`lua/pide/...`) | 架构与出口说明 |
|---|---|---|
| `init.lua`, `keys.lua`, `menus.lua`, `health.lua` | 保持顶层 [L4] | `init` 作组合根；`health` 改读 `pide.config` |
| `util.lua`, `process.lua` | 保持顶层 [L0] + 新增 `config.lua`, `lifecycle.lua` | `process` 留 L0 直供锁与进程；`util` 增 `split_lines` |
| `workspace.lua` | `workspace/init.lua` + `workspace/source.lua` | `init` 持注册表查询（`is_read_only`/`find_workspace_for_path`/`resolve_buffer_context`），`source` 仅放接收 `ws`/`ws_root` 的纯原语 |
| `storage/lock/fs/mount/buffer_guard.lua` | `workspace/{storage,lock,fs,mount,buffer_guard}.lua` | 转为 `workspace` 私有实现（`lock` 用 `pide.process`） |
| `thread.lua` | `thread/init.lua` | 边界整理与内部封装（23 保留 + 4 新增 = 27 项），提供 `run_ephemeral` 与 `transcript_format` 子表 |
| `thread_{runtime,store,queue,fork}.lua` | `thread/{runtime,store,queue,fork}.lua` | 转为 `thread` 内部实现 |
| `agent.lua` | `thread/transport_pi.lua` | 生产 Pi JSONL RPC `adapter`（用 L0 `pide.process`/`pide.config`） |
| `transcript.lua`, `transcript_format.lua` | `thread/{transcript,transcript_format}.lua` | 内部实现，`buffers` 统一经 `thread.transcript_format` 子表调用 |
| `comments.lua` | `comments/init.lua` + `comments/state.lua` | `state` 持内存状态与事件解环，`init` 作唯一深门面（含一次性 `configure`） |
| `comment_store.lua` | `comments/store.lua` | 抽走通用源码原语后，仅保留纯 `comments.json` 序列化与快照 |
| `comment_{relocate,dispatch,protocol,anchors,dock,dock_format,float,format}.lua` | `comments/*.lua` | 内部直接单向协作，移除全部 3 个运行时 setter 与 4 处透传 |
| `review.lua` | `review/init.lua` | 唯一深门面 + 域级可见非挂起 `diffopt` 协调 |
| `review_layout.lua` + `review_format.lua` | `review/session.lua` | 合并私有会话与纯 `plan_layout`，内联 82 行 `review_format` |
| `review_diff.lua` | `review/diff.lua` | 读源码改调 `pide.workspace`，刷锚点调 `pide.comments.refresh_anchors` |
| `merge.lua` | `merge/init.lua` + `merge/core.lua` | 拆出 `core` 防止 `init <-> wizard` 循环加载 |
| `merge_{collect,format,wizard,wizard_format}.lua` | `merge/*.lua` | `collect` 改调 `workspace.extract_citations`，`wizard` 读 `thread.THINKING_LEVELS` |
| `merge_summary.lua` | `merge/synthesizer.lua` | 删 5 处重导出，Pi 侧改调 `pide.thread.run_ephemeral` |
| `views/view_stack/tabline/buffers/nav/floats/send_keys/selection_ask/thread_actions/thread_tree/citations.lua` | `ui/*.lua` + `ui/{init,actions,tab_session}.lua` | `actions` 叶子底座防 `init<->internal` 环；`fork_and_open` 移至 `tabline` |

### 3.4 六大域内部无环依赖图（杜绝域内循环 `require`）

仅规定跨域 DAG 不足以防止域内循环加载（例如现有 `comment_relocate -> comment_dispatch -> comments`、`tabline <-> thread_actions`，或内部子模块为读注入动作而反向 `require` 本域 `init.lua`）。各域内部必须严格遵守以下单向拓扑（**任何内部子模块严禁 `require` 本域 `init`**）：

```text
1. workspace/ 内部 DAG（严禁 source 反向调用 workspace/init）:
   init ──> { storage, buffer_guard, source }
     (is_read_only / find_workspace_for_path / resolve_buffer_context 留在 init，
      向下调用 source 纯函数，杜绝 init <-> source 成环)
   storage ──> { lock, mount, fs }
   { lock, mount, buffer_guard, source } ──> fs   (lock 另调 L0 pide.process)

2. thread/ 内部 DAG:
   init ──> { fork, runtime, queue, store, transcript, transcript_format, transport_pi }
   fork ──> { transport_pi, store, transcript }
   runtime ──> { transport_pi, queue, store, transcript }
   transcript_format ──> transcript

3. comments/ 内部 DAG（state.lua 同时持评论状态与 open_review_comment 配置）:
   init ──> { dock, float, anchors, dispatch, relocate, state }
   dock ──> { dispatch, float, dock_format, state }  ;  dock_format ──> format
   float ──> { format, state }                       ;  anchors ──> state
   dispatch ──> { relocate, protocol, state }        ;  protocol ──> format
   relocate ──> state                                ;  state ──> store

4. ui/ 内部 DAG（独立叶子 actions.lua 承载动作表，彻底杜绝 init <-> 子模块成环）:
   init ──> { actions, thread_tree, selection_ask, nav, tabline, view_stack,
              views, buffers, floats, send_keys, citations, tab_session }
   thread_tree ──> { view_stack, tabline, actions }
   view_stack  ──> { nav, tabline, views, tab_session }
   nav         ──> { tabline, views, buffers, tab_session }
   selection_ask ──> { floats, tabline, views }
   tabline     ──> { thread_actions, views, tab_session, actions }
   thread_actions ──> { views, buffers, citations, send_keys, actions }
   views       ──> { buffers, send_keys, tab_session, actions }
   actions     ──> (仅依赖 L0 pide.util，零域内依赖叶子模块)

5. review/ 内部 DAG:
   init ──> { session, diff }   ;   session ──> diff  (review_format 内联进 session)

6. merge/ 内部 DAG（拆出 core.lua 防止 init <-> wizard 互相顶层 require）:
   init ──> { wizard, core, format }  ;   wizard ──> { core, wizard_format }
   core ──> { synthesizer, collect, format }   ;   synthesizer ──> format
```

### 3.5 `pide.workspace` 全量公开接口契约（29 项）与 ADR 白盒测试边界（供 `#64` / `#45` 执行）

为保证 `#45 (T07b)` 真正做到 **100% 纯 `git mv` + 路径替换**，在 `#64 (T07a)` 一次性补齐 `pide.workspace` 门面并完成全部外部生产调用切换（共 29 项导出）：

| 分组 | `pide.workspace` 公开签名 | 内部归属 | 外部生产/测试消费方 |
|---|---|---|---|
| **工作区与 Git 生命周期（既有 12 项）** | `open_default`, `open_managed`, `create_managed`, `switch`, `status`, `get`, `list`, `current`, `project_id`, `resolve_commit_sha`, `set_thread_status_provider`, `reset`（内含 `storage.close_all` + `buffer_guard.reset`） | `init` | 全域与测试套件 |
| **Buffer 守卫与存储协调（新增 6 项）** | `track_new_files()`, `attach_buffer_guard()`, `open_file_safely(path, line)`, `refresh_external_changes(target, opts?)`, `on_buffer_refresh(fn) -> unsub`, `close_all_stores()` | `buffer_guard` / `storage` | `plugin/pide.lua`, `citations`, `comment_dock`, `comment_relocate`, `review`, `thread`, `thread_runtime`, 集成测试 |
| **注册表感知上下文查询（新增 3 项）** | `is_read_only(ws_or_id) -> boolean`, `find_workspace_for_path(abs_path) -> ws\|nil`, `resolve_buffer_context(buf?) -> ctx\|nil, err?` | `init`（单向调 `source`） | `comments`, `review`, `merge` |
| **纯源码 / SHA / 引用原语（新增 8 项）** | `read_file(path)`, `relative_path(ws_root, abs_path)`, `resolve_base_ref(ws_root, rev?)`, `find_loaded_file_buf(abs_path)`, `read_current_lines(abs_path, ws_root?, rev?)`, `lines_from_text(text)`, `build_basis(lines)`, `extract_citations(text, base_dir)` | `source`（零 `workspace` 回引） | `comment_store`, `review_diff`, `citations`, `merge_collect` |

> **ADR 底层协议/文件系统白盒单测边界说明**：
> - **全部生产代码（`lua/**`、`plugin/**`）与全部跨域/集成测试**一律 100% 走 `<domain>/init.lua` 公开门面（`0` 例外）；
> - 为避免向生产接口注入仅测试使用的钩子（如 `set_mount_detector_for_test`），`tests/smoke.lua` 明确限定 **仅 2 个域专属底层 ADR 白盒单测文件** 可直连本域底层实现：`tests/test_workspace.lua` 可访问 `pide.workspace.{storage,mount,lock,buffer_guard}`（验证 ADR-0002 单写锁崩溃接管与 ADR-0005 NFS 只读降级）；`tests/test_agent.lua` 可访问 `pide.thread.transport_pi`（验证 ADR-0001 JSONL 分包粘包与 EOF 回收；原 `test_merge.lua:1291` 的 `agent.spawn` 单测同步迁入 `test_agent.lua`）。

---

## 4. 六项架构深化详细设计（Before / After）

### 4.1 深化项 A（前置地基）：纯 L0 `lifecycle` 执行器 + L4 组合根（消灭 23 步手写 Reset）

- **涉及文件**：`lua/pide/lifecycle.lua`（新增）、`lua/pide/init.lua`、`tests/helpers.lua`
- **依赖分类**：`local-substitutable` | **推荐强度**：`Strong`

```text
BEFORE（调用方必须记住全部 23 个内部模块及精确销毁顺序）:
  init.lua:         tabline.enable -> keys.setup -> anchors.enable ->
                    dispatch.enable -> relocate.enable -> dock.enable ->
                    review.enable -> views.set_comments_winbar_provider
  tests/helpers.lua:
    [1. keys/menus/floats] -> [2. dock/review/tree/stack] ->
    [3. comments 5 modules] -> [4. nav/views/tabline/buffers] ->
    [5. thread/agent/workspace/storage/buffer_guard]   (漏 1 个即污染测试)

AFTER（L4 init.lua 作唯一组合根注册编排，L0 lifecycle 仅作零上层依赖执行器）:
  +------------------------+                           +------------------+
  | L4 pide.init (组合根)  |-- register(spec, order) ->|                  |
  | 显式注册各域启停钩子   |-- enable_all() ---------->|  L0 lifecycle    |
  +------------------------+                           |  (纯有序注册表   |
  +------------------------+                           |   逆序回收+聚合  |
  |     test teardown      |-- reset_all() ----------->|   零 L1–L4 依赖) |
  +------------------------+                           +------------------+
  (生产 VimLeavePre 独立保持 ADR-0002 pcall + 进程组/锁回收，绝不混调 reset_all)
```

- **问题**：23 个模块的启用与清理顺序硬编码在 `init.lua` 和 `tests/helpers.lua`，新增有状态模块极易漏配或顺序漂移。
- **分层澄清与方案**（消除“L0 是否反向调用 L1–L3”的歧义）：
  - 虽然让 L1–L3 模块在加载时向 L0 自注册在 `require` 箭头方向上并未反向依赖，但**隐式加载期自注册会导致启停顺序取决于首次 `require` 时机**，不够透明确定。
  - 因此明确采用 **L0 纯执行器 + L4 显式组合根** 模式：
    1. L0 `pide.lifecycle` 绝不 `require` 任何 L1–L4 模块，仅提供幂等注册、按序启用、逆序清理与错误聚合原语；
    2. L4 `pide.init` 作为唯一组合根（Composition Root），集中声明各域生命周期顺序；
    3. **严格隔离生产退出与测试重置**：生产 `VimLeavePre` 继续严格遵守 ADR-0002（全程 `pcall` 隔离，仅执行 detached 进程组先停后等与 `.pide/` 单写锁释放），绝不混入测试专用 `reset_all()`。

---

### 4.2 深化项 B（最高收益）：深化 `comments` 生命周期模块（拆 `state.lua` 防域内环）

- **涉及文件**：`lua/pide/comments/{init,state,store,relocate,dispatch,protocol,anchors,dock,dock_format,float,format}.lua`
- **依赖分类**：`local-substitutable` | **推荐强度**：`Strong`

```text
BEFORE（8 模块靠运行时 setter 拼装，且 relocate -> dispatch -> comments 潜藏环）:
  comments <----(set_inflight_checker)---- comment_dispatch ---> comment_protocol
     ^                                            ^
     |                                            | (set_relocate_hook)
  comment_store                            comment_relocate
  (混杂 9 个通用源码/SHA 原语)     comment_dock ---(set_review_opener)---> review

AFTER（init.lua 编排门面 + state.lua 纯状态底座，域内 100% 单向无环）:
          [ dock.lua ]      [ float.lua ]      [ anchors.lua ]
                \                 |                  /
                 v                v                 v
  - - - - - - - - - - - -  comments/init.lua seam  - - - - - - - - - - - -
  +======================================================================+
  |                  pide.comments  (DEEP MODULE)                        |
  |  init.lua  : 对外唯一门面与内部组装（create/edit/send/dock/float/锚点）|
  |  dispatch  ──> relocate ──> state.lua (内存态+in_flight+事件) ──> store |
  |  (零循环 require，彻底删除全部 3 个运行时 setter 与 4 处协议重导出)   |
  +========================+======================+======================+
                           |                      |
                    - - seam - -           - - seam - -
                           v                      v
                   [ pide.thread ]       [ pide.workspace ] (提供通用源码原语)
```

- **问题**：现有 `comment_relocate -> comment_dispatch -> comments` 若直接把 `comments.lua` 变成同时加载 `dispatch`/`relocate` 的 `comments/init.lua`，会立即产生循环 `require`；同时 `comment_store` 混入了被 `review` 重度调用的通用文件/SHA/buffer 原语。
- **方案**：
  1. 先将通用路径/Git SHA/buffer/源码读取原语下沉至 `pide.workspace`（`T07a #64`），`comments/store.lua` 只保留纯 `comments.json` 序列化与快照；
  2. 拆出 `comments/state.lua` 持有内存评论表、在途标记与变更广播，`dispatch -> relocate -> state -> store` 单向依赖，`comments/init.lua` 只做顶层编排与对外门面，彻底杜绝循环加载；
  3. Dock `<CR>` 跳 Diff Base 侧改为由 L4 `init.setup()` 通过一次性配置注入 `comments.configure({ open_review_comment = review.open_for_comment })`：**配置值存入底层 `comments/state.lua`**，由 `dock.lua` 单向向下从 `state.lua` 读取（杜绝 `dock -> comments/init` 回指成环；重入幂等覆盖、`reset()` 清空、缺失时安全提示），彻底删除 `set_review_opener`。
- **ADR-0003 约束**：保持 `id` + `snapshot` 不可变、持久化 `basis`、两阶段 `vim.text.diff` 重定位、脏 buffer 优先与批量非 `fsync` 打字节流不变。

---

### 4.3 深化项 C：封装 `review` 未提交 Diff 会话模块（保留 `suspended` 语义）

- **涉及文件**：`lua/pide/review/{init,session,diff}.lua`（吸收 `review_layout.lua` 与 `review_format.lua`）
- **依赖分类**：`in-process` | **推荐强度**：`Strong`

```text
BEFORE（19 字段可变状态袋跨 3 模块泄漏读写 + 直连 comment_store/anchors）:
                 +-----------------------------------+
                 | PideReviewState (19 mutable fields)|
                 | scratch_bufs · tagged · in_sync    |
                 +-----+-----------+-----------+-----+
                       ^           ^           ^
               +-------+--+  +-----+-----+  +--+-------+
               |  review  |->|  layout   |->|   diff   |
               +----------+  +-----+-----+  +----------+

AFTER（私有会话状态 + 纯布局决策 + 严格保留 diffopt 挂起恢复语义）:
             [ :PideReview ]           [ L4 Dock <CR> 协调 ]
                    \                           /
                     v                         v
  - - - - - - - - - - - -  review/init.lua seam  - - - - - - - - - - - -
  +====================================================================+
  |                   pide.review  (DEEP MODULE)                       |
  |  init.lua    : open / close / toggle_side / next_file / current    |
  |                + 域级 diffopt 协调（无可见非挂起会话时立即恢复）   |
  |  session.lua : 私有会话实例 + 纯 plan_layout(width, docks) + winbar |
  |  diff.lua    : 无状态 Git SHA Diff（读 workspace 原语 + 刷评论锚点）|
  +====================================================================+
```

- **问题**：`review`、`review_layout`、`review_diff` 共同直接修改同一个 19 字段 `PideReviewState` 表；`review_format` 仅 82 行过浅；`review_diff` 跨界调 `comment_store`。
- **方案与关键行为澄清**：
  - 状态所有权完全收进 `review/session.lua`（对外不暴露原始可变状态表），宽/窄与 3 栏预算提炼为无副作用纯函数 `plan_layout`，`diff.lua` 改为调 `pide.workspace` 源码原语并返回不可变结果，内联 `review_format.lua`。
  - **`diffopt` 挂起（`suspended`）语义澄清**：当前实现（`lua/pide/review.lua:29-43` `has_visible_review()`）在**最后一个可见且未 `suspended` 的 Review 消失时**即恢复全局 `vim.o.diffopt`（包括在 `:PideReview` 之上推入 `<leader>at` Thread Tree 或 `<leader>am` Merge 向导将 Review 挂起时）。重构必须 100% 保留该 `not st.suspended` 判定，绝不能误改为“仅当会话彻底关闭时才恢复”。

---

### 4.4 深化项 D：`thread` 边界整理与内部封装（附 28 项迁移表与 `run_ephemeral` 契约）

- **涉及文件**：`lua/pide/thread/{init,runtime,store,queue,fork,transcript,transcript_format,transport_pi}.lua`
- **依赖分类**：`ports & adapters` | **推荐强度**：`Worth exploring`

```text
AFTER（边界整理：封死底层句柄与内部穿透，保留 23 项 + 新增 4 项 = 27 项）:
  +-------------------------------------------------------------------+
  | Public Interface (pide.thread):                                   |
  |   生命周期/动作 : create / fork / send / stop / interrupt /       |
  |                   compact / set_model / set_thinking /            |
  |                   available_models / run_ephemeral                |
  |   队列/草稿/视图: withdraw_queue_item / withdraw_head_queue_item /|
  |                   user_queue_count / has_dedupe_key /             |
  |                   update_draft / set_viewed                       |
  |   查询/事件/恢复: get / list / on_event / on_turn_complete /      |
  |                   on_comment_rollback / reconcile /               |
  |                   restore_workspace / reset                       |
  |   跨域渲染与常量: transcript_format(子表) / resolve_fork_entry_id/|
  |                   PHASE1_HISTORY_FORK_ERR / THINKING_LEVELS       |
  +-------------------------------------------------------------------+
  | 私有实现：runtime · queue · fork · store · transcript · pi_rpc    |
  +-------------------------------------------------------------------+
```

- **定性澄清（“边界整理与内部封装”而非激进缩减函数数）**：
  - 原 `thread.lua` 共 28 项导出，移除 5 项非必要/泄漏内部句柄的导出后保留 **23 项**，再补入 4 项消除跨目录穿透的正式出口后共 **27 项**。核心收益在于**封死外部绕过状态机直拿 RPC `client` 或直连内部子模块**，而非追求表面函数个数最少。
  - **关于 `get`/`list` 返回表引用的边界说明**：现有 UI（tabline/winbar/40ms 流式）、Comments 与 Merge 全链路均直接按只读约定访问 `Thread` 表字段；本次结构收口**保持现有表引用契约不变**，不引入深拷贝或代理表以免破坏高频渲染性能或混入数据模型重写。
- **全量 28 个既有导出函数的审计与迁移表**（基于 `main@44da14b` 实测调用点，零遗漏）：
  1. **保留核心生产接口（23 项）**：`create`（6 处生产）、`fork`（1 处）、`send`（7 处）、`withdraw_queue_item`（`nav`）、`withdraw_head_queue_item`（`thread_actions`）、`user_queue_count`（`views`）、`has_dedupe_key`（`comment_dispatch`）、`stop`、`interrupt`（2 处）、`compact`（`menus`）、`set_model`（`menus`）、`set_thinking`（`menus`）、`available_models`（`menus`/`merge_wizard`）、`update_draft`（`buffers`/`thread_actions`）、`set_viewed`（`views`/`selection_ask`/`comment_dispatch` 共 5 处）、`get`（20 处）、`list`（11 处）、`on_event`（7 处）、`on_turn_complete`（`comment_dispatch`）、`on_comment_rollback`（`comment_dispatch`）、`reconcile`、`restore_workspace`、`reset`（`reset` 内部同步负责 `transport_pi.stop_all`）。
  2. **移除/收归内部（5 项，均已确认 0 外部生产调用）**：
     - `get_client`：0 生产调用；2 个测试文件改为断言公开状态/消息；
     - `rollback_queued_items`：0 外部调用，收归 `thread` 内部私有；
     - `detach_ui` / `mark_read`：0 生产调用；各 1 处单测统一迁移至等价的 `set_viewed(id, false/true)`；
     - `fork_thread`：0 生产调用；1 处单测统一用 `thread.fork`。
  3. **新增 4 项显式边界出口（不使用字符串 `kind` 分发器）**：
     - `THINKING_LEVELS`：`string[]`，自 `menus` 下沉至 L1，供 `menus` 与 `merge` 共享；
     - `transcript_format`：直接导出只读函数子表 `{ render_thread_lines, format_assistant_block, format_live_tools, summarize_tool_result }`，供 `ui/buffers` 按原签名调用（消除 `buffers -> pide.transcript_format`；通用 `split_lines` 迁入 L0 `pide.util`）；
     - `resolve_fork_entry_id(th)` + `PHASE1_HISTORY_FORK_ERR`：供 `ui/thread_tree` 调用（消除 `thread_tree -> pide.thread_fork`）；
     - `run_ephemeral(opts)` 唯一权威契约（与 `#62` / `#65` 严格一致）：
       - **入参**：`{ prompt: string, cwd: string, provider?: string, model?: string, thinking?: string, timeout_ms?: integer, command?: string|string[] }`（`command` 内部经 `pide.config.normalize_command` 归一化，完整兼容既有 `string|string[]` 调用；空字符串 `provider = ""` 视为 `nil` 绝不拼接前导 `/`）；
       - **不持久化保证**：固定 `--no-session --no-tools`，零 Thread 记录、零 `.pide/` 写入、零全局事件；
       - **结构化返回 `{ ok: boolean, text?: string, reason?: string, error?: string, cancelled?: boolean }`**：
         1. 正常完成且助手文本非空 → `{ ok = true, text = reply }`；
         2. `spawn` 失败或可执行文件缺失 → `{ ok = false, reason = "spawn_error", error = spawn_err or "failed to spawn Pi" }`；
         3. `get_state`/`set_model`/`set_thinking_level`/`prompt` RPC 失败或进程非零提前退出 → `{ ok = false, reason = "rpc_error"|"exit_error", error = detail }`（若 `call_sync` 返回 `"rpc cancelled"` 则归入第 6 类取消）；
         4. 回合结束但助手文本为空 → `{ ok = false, reason = "empty_output", error = "empty response" }`；
         5. 超时未完成 → `{ ok = false, reason = "timeout", error = "timeout" }`；
         6. `vim.wait` 返回 `-2`（用户 `<C-c>` 中断）或 `"rpc cancelled"` → `{ ok = false, reason = "cancelled", cancelled = true, error = "cancelled" }`；
       - **进程组回收**：所有路径均在 `finally`（`pcall` 保护）经 `pide.process.stop_group` 强制回收子进程组。
- **关于 `InMemoryTransport`（移出关键路径）**：明确归类为可选测试替身（test double），不阻塞 `#60`。

---

### 4.5 深化项 E：收口 `merge` Handoff 流水线（严格先切接口、再封 `thread/`、最后搬 `merge/`）

- **涉及文件**：`lua/pide/merge/{init,core,collect,format,synthesizer,wizard,wizard_format}.lua`
- **依赖分类**：`ports & adapters` | **推荐强度**：`Worth exploring`

- **问题**：`merge_summary` 透传重导出了 5 个函数，且直连 `agent`/`transcript`；`merge_collect` 直连 `citations`；`merge` 直连 `thread_store`；同时若 `merge/init.lua` 顶层加载 `wizard` 而 `wizard` 又顶层加载 `merge`，会形成域内环。
- **方案与严格顺序（修复 `#50/#65` 依赖倒置与 `fallback_reason` 兼容映射）**：
  1. **`T09 (#47)` 内部去重导出 + 拆 `merge_core.lua`**：删除 `merge_summary` 5 处透传重导出，显式分离 `Pi` / `Template` 双 adapter，并在此步提前拆出 `merge_core.lua`（`merge -> {wizard, core, format}`、`wizard -> {core, wizard_format}` 零循环，路径保持平铺）；
  2. **`T15a (#65)` 跨层接口切换与错误文案精确映射（必须在 `T12b #50` 封闭 `thread/` 目录之前执行！）**：
     - 将 `merge_summary` 切换为 `pide.thread.run_ephemeral(opts)`，并**显式按结构化 `res.reason` 映射回既有 `fallback_reason` 文案**，100% 兼容 `tests/test_merge.lua:483` 等回归断言：`reason == "timeout"` → `"summary synthesis timeout"`（含 `"timeout"` 子串）、`reason == "cancelled"` → `"summary synthesis cancelled"`、`reason == "empty_output"` → `"empty summary from Pi"`、其余错误 → `res.error or "summary synthesis failed"`、返回文本缺段（`not has_required_sections`）→ `"incomplete Pi summary sections"`；
     - 同步将 `merge_collect` 切换为 `pide.workspace.extract_citations`、`merge_core` 切换为 `pide.workspace.is_read_only`，在 `#50` 移走 `agent.lua`/`transcript.lua` 前清零 `merge` 对它们的依赖；
  3. **`T15b (#53)` 100% 纯目录收口**：在 `#50` 之后仅执行 `git mv` 7 个文件入 `lua/pide/merge/` 与外部路径替换，零结构或行为变更。

---

### 4.6 深化项 F：极薄 `tab_session` 协调器与强类型 `ui.configure_actions`

- **涉及文件**：`lua/pide/ui/{init,tab_session,tabline,views,view_stack,buffers,nav,floats,send_keys,selection_ask,thread_actions,thread_tree,citations}.lua`
- **依赖分类**：`in-process` | **推荐强度**：`Worth exploring`

#### 状态所有权与 `tab_session` 薄边界澄清

注：1 个 Workspace 最多绑定 1 个原生 Tabpage（`lua/pide/workspace.lua:37-460`），`tabs_by_ws` 留在 Workspace 作用域是为了 `TabClosed` 后切回 Workspace 时恢复页签列表。同时，**为避免把 `tab_session` 变成新的状态中心（god object）**，明确限定其职责：

| 状态 | 应有作用域 | 持有模块 | 生命周期与恢复语义 |
|---|---|---|---|
| Workspace 页签集合、活跃索引 (`tabs_by_ws`, `active_idx_by_ws`) | **Workspace** | `ui/tabline.lua` | `TabClosed` 保留，切回 Workspace 恢复 |
| 各 UI 模块自有窗口/栈/面板/浮窗表 | **Tabpage（各模块私有）** | `views` / `view_stack` / `nav` / `floats` 各自局部持有 | 向 `tab_session.on_tab_closed` 注册清理，不搬入中心大表 |
| `TabClosed` 统一分发 + `pide://` URI 构建/解析 | **Tabpage 协调层** | `ui/tab_session.lua`（~80 行薄模块） | 单一 `TabClosed` autocmd 按序触发已注册清理回调 |
| Review Diff 会话 (`active_reviews[tab]`) | **L3 Review** | `review/session.lua`（禁止入 L2 UI） | 经 `ui.on_tab_closed` 注册清理 |
| 全局 `diffopt` 备份与恢复 | **L3 Review 域级** | `review/init.lua` | **无可见且未 `suspended` 的 Review 时立即恢复** |

- **用独立叶子模块 `ui_actions.lua`（`→ ui/actions.lua`）承载动作表，彻底杜绝 `ui/init <-> 子模块` 成环**：
  - 若让 `views`/`thread_actions`/`thread_tree` 通过 `require("pide.ui")` 读取动作，而 `#56` 的 `ui/init.lua` 又顶层加载这些子模块，会产生 `ui/init <-> views/thread_actions/thread_tree` 循环加载。
  - 因此在阶段 0 `#61` **同时新建纯叶子 `lua/pide/ui_actions.lua`（仅依赖 L0 `pide.util`，`#57` 迁为 `ui/actions.lua`）与极薄门面 `lua/pide/ui.lua`**：
    - `ui_actions` 持有 `---@class PideUiActions`（固定字段：`open_more_menu`、`open_model_picker`、`open_merge`、`toggle_comments`、`format_comments_badge`），提供 `configure(spec)`、`invoke(name, ...)`、`reset()`；
    - UI 内部子模块（`views`、`tabline`、`thread_actions`、`thread_tree`）**单向向下依赖 `ui_actions`**，严禁 `require("pide.ui")`；外部 L4 `init.setup()` 则通过公开门面 `ui.configure_actions(spec)` 一次性注入（重复 `setup()` 幂等覆盖、缺失安全空操作并经 `util.notify` 提示、`ui.reset()` 同步重置 `ui_actions`）；
    - Neovim 状态栏/页签栏 `%!`/`%N@v:lua.fn@` 仅向回调传递整数 `minwid`，因此统一在对应公开门面上提供具名入口（`pide.ui._render_tabline`、`_click_tab`、`_click_thread_chip`、`_click_more_menu`、`_click_comments`；`pide.review._click_prev/_next/_close/_toggle_side`），零跨上层或子模块 `v:lua.require`。
  - 同时在 `#46` 将 `fork_and_open` 迁入 `tabline.lua`（同步更新 `menus.lua:98` 与 `thread_tree.lua:447`），彻底消除 `thread_actions.lua:53 -> tabline` 延迟回边。

#### `pide.ui` 全量公开接口契约（共 48 个公开签名，供 `#56 T18` 执行，以 `#39` 审计脚本实时核验）

基线外部生产文件对 11 个 UI 模块共有 40 个不同 `module.fn` 调用点；扣除迁入 `workspace.extract_citations`（`#64`）与被 `configure_actions` 替代的 `set_comments_winbar_provider`（剩 38 处存量能力），并加上生命周期、动作注入与 `%!`/`%N@` 具名回调入口后，完整门面共 **48 个公开签名**（36 个顶层方法 + `ui.floats` 6 项 + `ui.send_keys` 6 项），**零暴露内部可变窗口/面板状态表**（原 `nav.current_nav(tab)` 收窄为布尔 `ui.is_nav_open(tab)`）：

| 分组 | `pide.ui` 公开签名（合计 48 项） | 内部归属 | 外部生产消费方 |
|---|---|---|---|
| **生命周期与编辑器回调（9 项）** | `enable()`, `reset()`, `configure_actions(spec: PideUiActions)`, `on_tab_closed(fn) -> unsub`, `_render_tabline()`, `_click_tab(minwid)`, `_click_thread_chip(minwid)`, `_click_more_menu(minwid)`, `_click_comments(minwid)` | `init` / `actions` / `tab_session` / `tabline` | `init`, `review`, Neovim `%!`/`%@` |
| **页签与工作区上下文（10 项）** | `open_thread(id?, opts?) -> th\|nil, err?`, `fork_and_open(id?, opts?) -> th\|nil, err?`, `activate_tab(idx, ws_id?, opts?) -> tab\|nil, err?`, `cycle_tab(delta) -> tab\|nil, err?`, `active_ws_id() -> string\|nil`, `resolve_active_thread(opts?) -> th\|nil, err?`, `register_diff_tab(opts) -> idx\|nil, err?`, `set_active_diff_tab(ws_id, id)`, `set_active_tab_index(ws_id, idx)`, `on_after_tab_switch(fn) -> unsub` | `tabline` | `plugin`, `keys`, `menus`, `comments`, `review`, `merge` |
| **Thread 视图与命令（8 项）** | `active_thread_id(tab?) -> string\|nil`, `is_thread_visible(id) -> boolean`, `refresh_winbars(tab?)`, `sync_composer(id)`, `send_command(opts?) -> res\|nil, err?`, `open_selection_ask(opts?) -> handle\|nil, err?`, `open_thread_tree()`, `toggle_thread_tree()` | `views` / `buffers` / `thread_actions` / `selection_ask` / `thread_tree` | `plugin`, `keys`, `menus`, `comments` |
| **侧栏与视图栈（9 项）** | `toggle_nav()`, `close_nav(tab?)`, `is_nav_open(tab?) -> boolean`, `on_nav_toggle(fn) -> unsub`, `toggle_queue_shelf()`, `push_view(opts) -> frame, err?`, `pop_view(tab?) -> boolean`, `drop_view_frame(tab, frame)`, `top_view(tab?) -> frame\|nil` | `nav` / `view_stack` | `keys`, `review`, `merge` |
| **子表 `ui.floats`（6 项）** | `open(opts)`, `open_anchored(opts)`, `open_picker(opts)`, `open_input(opts)`, `close_overlays()`, `leave_insert()` | `floats` / `views` | `keys`, `menus`, `comments`, `review`, `merge` |
| **子表 `ui.send_keys`（6 项）** | `resolve(cfg?)`, `resolve_or_default(cfg?)`, `is_banned(lhs)`, `format_hint(res)`, `bind_composer(buf, cfg, fn)`, `parse_command_args(raw, bang)` | `send_keys` | `keys`, `comments`, `merge` |

---

## 5. 渐进式（Ratchet）静态守卫与测试策略

### 5.1 用渐进式静态守卫精确区分模块依赖与编辑器回调、锁死跨域与域内 DAG（`tests/smoke.lua`）

为解决“平铺存量尚未深化时不能直接跑最终允许边表”与“`v:lua.require` 编辑器回调不等于模块加载边”两个关键问题，`#39 (T01)` 落地结构清晰的静态守卫并附正/反向单测夹具：

```text
静态守卫精确规则（tests/smoke.lua）：
  1. 双类引用提取 + 正/反向扫描器单测夹具：
     - 扫描 lua/pide/**/*.lua、plugin/pide.lua 与 tests/*.lua；
     - 显式区分两类引用：
       (a) lua_require：文件顶层或函数内延迟 require("pide...") / require 'pide...'（真实模块依赖）；
       (b) vlua_callback：statusline/winbar/tabline 字符串中的 v:lua.require'pide...'（宿主外部回调入口）；
     - 在 #39 附正/反向字符串 fixture 单测，验证双/单引号、无括号、函数内 require、v:lua.require、
       环检测与逆向边拦截均无漏检/误判。
  2. 四条硬规则（4a 与 4b 显式分离）：
     - [规则 1: 禁回指 L4] L0–L3 的 lua_require 与 vlua_callback 均禁止指向 pide / keys / menus / health；
     - [规则 2: 域封装自发现]
       * 凡磁盘已存在 lua/pide/<domain>/init.lua 的域，lua/** 与 plugin/** 外部对该域内部子模块或遗留
         平铺名的 lua_require / vlua_callback 立即强制为 0（vlua_callback 永远只允许指向顶层公开门面）；
       * tests/*.lua 跨域/集成套件同样零穿透，仅显式白盒授权 test_workspace.lua 访问
         pide.workspace.{storage,mount,lock,buffer_guard}、test_agent.lua 访问 pide.thread.transport_pi；
     - [规则 3: 跨域 4 层方向] lua_require 与 vlua_callback 均须遵守 L0 <- L1 <- L2 <- L3(并列) <- L4；
     - [规则 4a: 全局域内零循环（#39 立即对全 6 域生效）] 对每域内部 lua_require 图执行拓扑排序判环
       （注：同域子模块向本域门面注册的 vlua_callback 字符串属宿主点击入口，不计作 sub->init 加载边；
        但任何真实 lua_require("pide.<own_domain>") 一律计作回指 init 边并立即判环失败！）；
     - [规则 4b: 3.4 最终域内允许边矩阵（按域深化哨兵自动激活，零 smoke.lua 并发冲突）]
       当检测到某域已完成深化或收口（存在 workspace_source.lua / merge_core.lua / comment_state.lua /
       review_session.lua 或对应 lua/pide/<domain>/init.lua）时，立即对该域自动执行 3.4 允许边白名单校验！
  3. 棘轮白名单（只减不增）：
     - LEGACY_LAYER_ALLOWLIST：仅基线 14 条 L1–L3 -> L4 边（含 views 的 v:lua.require'pide.menus'），在 #61 清零；
     - LEGACY_INTRA_CYCLE_ALLOWLIST：仅基线 tabline <-> thread_actions 1 条回边，在 #46 清零；
     - 至 #57 开启 ASSERT_ALL_6_DOMAINS_CLOSED = true（强制 6 域目录齐全，规则 2/4a/4b 全部永久零豁免）！
```

### 5.2 仓库文档与测试夹具整理

1. **删除过时计划**：在 `T01 (#39)` 删除已完成关闭的 `doc/plans/pide-phase1-final-plan.md`；在 Epic `#38` 终验（`T22 #60`）完成后删除本临时工作计划文档。
2. **保留 `doc/` 现有结构（取消低收益 `docs/` 拆分）**：`doc/prd.md`、`doc/ui.html` 与 `doc/pide.txt` 保持现有路径不变，不做搬迁以防破坏既有引用与历史链接。
3. **测试夹具整理**：优先复用 `tests/helpers.lua` 已有能力，逐个核实初始化与清理语义后再抽取等价部分；不预设全部套件适用同一 reset，也不以减少行数作为验收条件。

### 5.3 测试重构与正交化

**目标**：按可观察行为和被测 `seam` 分配职责，减少真正重复的设置与断言，同时保留
各层独有的故障检测能力。相同业务行为在不同 `seam` 出现不等于冗余；不能按测试名称、
行数或耗时直接删除。此前按“首个 test 前所有行”统计的 1,023 行只是粗略范围，
并非已证实的重复代码；套件耗时的具体原因也需要测量后再判断。

#### 覆盖职责与保留范围

| 行为 | 主要测试 `seam` / 责任 | 跨模块覆盖与核对重点 |
|---|---|---|
| Workspace 与生命周期 | `test_workspace.lua`：持久化、锁、脏 buffer、退出及恢复 | 保留真实文件系统、独立实例和进程生命周期场景，覆盖单写者及只读降级 |
| Pi transport 与 Thread | `test_agent.lua`：JSONL、状态和进程；`test_thread.lua`：队列、恢复、stop/interrupt/compact | 保留真实子进程与协议测试；检查队列草稿、引用、system 队列和回滚通知 |
| Comment 生命周期 | `test_comments.lua` / `test_comment_dock.lua`：状态、批次、回复、发送及回滚 | 保留初次发送与 follow-up 的状态恢复、选择状态、Dock 和不同队列路径 |
| 重定位与 Review | `test_review_relocate.lua`：ADR-0003 的 basis、重复引用、窗口与焦点等 | 逐条检查各回归的不同输入和断言，保留保守 outdated、脏 buffer、布局与多 Tab 行为 |
| Thread 视图与导航 | `test_thread_view.lua`、`test_keys_nav_floats.lua`、`test_thread_tree.lua` | 保留发送键契约、焦点、窗口、导航、Tree 和跨 Tab 隔离 |
| Merge | `test_merge.lua`：来源校验、合成与降级、向导、handoff、持久化和源不变性 | 保留失败、取消、重启及与 Thread 协作等不同路径 |
| 长 transcript 性能 | `test_perf_transcript.lua`：长历史、增量流、视图切换 | 保留 5,000+ 行、500 行初始加载、超过 2,000 行降级、200 chunk/s 工作负载及现有断言 |
| 用户关键闭环 | `test_phase1_e2e.lua`：Workspace/Thread/重启；Review/Comment；Fork/Tree/Merge | 保留少量端到端跨模块闭环和独有断言，不要求重演所有底层组合 |

#### 重叠审查：先建立证据，再调整

1. 为每个拟合并或删除的案例记录旧测试位置、输入、操作、断言、不变量、被测 `seam`
   和能检测的故障；映射到新测试的对应断言。相同结果若来自不同输入或不同故障路径，
   应分别保留；无法证明等价时保留原测试。
2. `test_thread.lua` 的四路径回滚主要保护队列、草稿、引用、system 队列与通知；
   `test_comment_dock.lua` 还验证初次评论和 follow-up 的持久状态、选中与回复恢复。
   不能因为两者都涉及回滚而删除任一层。
3. `test_thread_view.lua` 与 `test_perf_transcript.lua` 均检查懒加载和降级，但前者
   还检查 composer 焦点和引用跳转，后者检查自动 prepend、流式合并、无全量重绘、
   滚动及草稿恢复。逐断言核对后才可合并真正等价部分，性能门槛和独有行为不降低。
4. E2E 的长流程可拆分以改善失败定位，但先核对顺序、共享状态和重启是否是闭环的一部分；
   保留独有的跨模块不变量，不把集成验证全部换成局部测试。
5. 合并 Review 重复 quote、状态转换、窗口和焦点案例前，先核实失败模式是否相同；
   Merge 的取消、失败降级、持久化与源不变性也分别保留。

#### 夹具、隔离与真实环境

- 先盘点各套件现有 setup/teardown，复用 `tests/helpers.lua` 中临时 Git 仓库、
  `with_workspace`、等待与 reset 能力；只抽取语义一致的公共流程，场景专属规则留在场景内。
- 保持测试间独立：唯一临时目录和 Git 仓库、独立 `.pide/` 锁与 session、恢复 cwd、
  Neovim 选项、Tab/窗口/buffer、autocmd 和定时器；失败路径也要清理，并显式暴露清理失败。
  进程先按 ADR-0002 停止并等待、再清理文件；不得误杀其他实例。
- `make test` 的各套件在真实 Neovim headless 中运行；`tests/mock_pi.py` 是协议桩，
  不是真实 Pi 或模型。对进程、JSONL、重启、锁和窗口依赖的测试继续使用相应真实机制。
  内存 adapter 仅在确有 seam 且证明收益时用于不依赖这些机制的高层测试，不能取代协议测试。
- headless 不能证明真实终端按键协议和交互体验；保留单独的 TUI/终端及真实 Pi 人工验收。
  之前真实 Pi 的模型调用因 OAuth 401 未完成，本计划不把 mock 通过当作真实模型全链路通过。

#### 迁移与验收

1. R0 先保存测试清单和通过的基线，记录关键不变量及覆盖映射；每个架构阶段只迁移
   直接相关测试。先补齐等价的目标覆盖并运行，再删除经映射确认冗余的旧断言；
   保持每个 PR 可独立回滚，不混入无关功能变化。
2. 大流程拆分后分别运行相关套件，再运行 `make test` 和 `make check`；
   若行为或故障检测能力无法确认，保留旧覆盖。每个 PR 附旧→新映射及保留理由。
3. 性能测试继续检查 5,000+ 行、500 行初始加载、>2,000 行降级、5 ms 间隔的
   200 chunk 流、流式及切换时零全量重绘，以及现有合并更新和状态恢复断言。
   200 chunk/s 是输入工作负载，不凭此声称测得稳定吞吐量。
4. 在相同机器、Neovim 版本、命令和环境下，分别多次串行计时完整 `make test` 与
   目标套件，记录每次退出状态、耗时和 `PERF_METRICS`；报告波动而非仅比较单次值。
   之前约 70 秒的串行测量吞掉了退出状态，仅作参考，不能作为通过证据。
   不承诺特定行数或加速倍数；若性能退化，查明原因再决定是否接受。

---

## 6. 任务编排与 GitHub Issues（串行地基 + 双轨垂直域推进）

为保证每个 PR 均可独立回滚且 `make test` 全程 100% 绿灯，将架构收口组织为
**Epic `#38` 及关键路径子 Issue（`#39–#53, #55–#57, #60–#65`），并将非必要的测试正交化/内存替身（`#54, #58, #59`）移出关键路径**。

### 6.1 核心执行原则（含并发与规模澄清）

1. **行为变更与纯目录搬迁严格分 PR**：每个大域拆成「平铺路径下的行为/接口深化」与「零行为改动的纯 `git mv` + 路径切口 + 缩减棘轮白名单」两步，绝不在同一个 PR 混改状态机与目录结构。
2. **串行打地基 + 受控双轨垂直推进**（澄清“并行波次 vs 垂直域推进”）：
   - 共享入口热点（如 `lua/pide/init.lua`）必须**严格串行**（`#61 config` → `#40 lifecycle`，绝不宣称冲突文件可并行）；
   - 地基稳定后，不强行追求脆弱的 4 路横切修改，而是按**两条互不重叠的垂直业务轨**安全并行：**轨 A（`thread` → `merge`）** ∥ **轨 B（`comments` ∥ `review`）**，最后在被共同消费的 `ui` 域汇合收口。
3. **诚实评估改动规模**：`~200 行`（不含纯 `git mv`）仅作 PR 拆分预警线，不作硬性承诺；其中 `T11 (#49)` 与 `T12a (#62)` 涉及状态袋解耦与接口迁移，诚实预估为 **中高复杂度（~200–280 行）**，审查时以结构清晰和覆盖完整为准。
4. **砍除低收益与非阻塞项**：取消 `docs/` 目录拆分；将 `T16 (#54)`、`T20 (#58)`、`T21 (#59)` 全部移出 `#60` 的 `blocked_by`，避免拉长架构收口主线。

### 6.2 关键路径拓扑（ASCII，零文件竞争）

```text
阶段 0 串行地基（彻底消除 smoke.lua 与 init.lua 竞争）:
  [T01 #39 基线/审计/四规则守卫] ──> [T02a #61 L0 config + 薄ui动作 + 清L4白名单]
                                                    │
                                     [T02b #40 L0 lifecycle + L4组合根]
                                                    │
阶段 1 夹具收敛（4 组测试文件 100% 互不重叠）:      │
            ┌───────────────┬───────────────┬───────┴───────┐
            v               v               v               v
        [T03 #41]       [T04 #42]       [T05 #43]       [T06 #44]
            └───────┬───────┴───────┬───────┴───────┬───────┘
                    │               │               │
阶段 2 共享原语与薄协调器（#64 || #46 || #47 零重叠，再收口 #45）:
                    v               │               v
      [T07a #64 下沉纯源码原语]     │   [T08 #46 薄tab_session+清UI回边]
                    │               v       │               │
                    │     [T09 #47 merge去重导出+拆core]    v
                    │               │       │     [T13 #51 nav/floats清理]
                    └───────┬───────┼───────┘               │
                            v       │                       │
              [T07b #45 workspace/] │                       │
                    │               │                       │
阶段 3 双垂直业务轨（轨 A: thread+merge  ||  轨 B: comments+review，零共享文件）:
        ┌───────────┴───────────┐   │                       │
        v (垂直轨 A)            │   │                       │
  [T12a #62 thread整理+eph]     │   │                       │
        │                       v (垂直轨 B)                │
        ├───────────────┐ [T10 #48 cmt拆state] [T11 #49 rev深化+私有化] <─┘
        v               │       │                           │
  [T15a #65 merge切eph]◄┼───────────┘             [T14 #52 review/纯mv]
        │                       │                           │
  [T12b #50 thread/纯mv]        └─────────────┬─────────────┘
        │                                     v
  [T15b #53 merge/纯mv]         [T17a #63 comments.configure消钩子]
        │                                     │
        │                       [T17b #55 comments/纯mv]
        │                                     │
阶段 4 UI 汇合收口与终验:  └────────┬─────────┘ (且等 #51)
                                    v
                  [T18 #56 扩充完整 ui.lua(48项签名) + 生产切口]
                                    │
                  [T19 #57 ui/纯mv + 测试切口 + 6域零豁免封口]
                                    │
                  [T22 #60 全量复测 + 基线对比 + 删本临时计划]
```
*(注：上图中 `[T15a #65]` 仅依赖 `#47` 与 `#62`，不依赖轨 B；`#62 -> #65 -> #50 -> #53` 保证在 `#50` 移走 `agent.lua`/`transcript.lua` 前已清零 `merge` 对它们的引用。)*

### 6.3 关键路径子任务明细（24 个核心节点，任意并发对零文件重叠）

#### 阶段 0 — 串行地基（基线守卫 → 配置与叶子动作底座 → 组合根生命周期）

| ID | Issue | 任务 | `blocked-by` | 精确修改文件范围 | 复杂度预警 |
|---|---|---|---|---|---|
| **T01** | `#39` | 脚本化全仓审计、串行基线、删 `pide-phase1-final-plan.md`、落地 `smoke.lua` **4a/4b 分离静态守卫 + 正反向扫描单测夹具** | 无（唯一初始 `ready-for-agent`） | `tests/smoke.lua`、审计脚本、删 `doc/plans/pide-phase1-final-plan.md` | 中（~180 行） |
| **T02a** | `#61` | 新增 L0 `config.lua`、确认 L0 `process.lua`、增 `util.split_lines`、下沉 `THINKING_LEVELS`、新建纯叶子 `ui_actions.lua` + 极薄 `ui.lua` 清零全部 L1–L3→L4 边与 `LEGACY_LAYER_ALLOWLIST` | `#39` | `config.lua`(新)、`ui_actions.lua`(新)、`ui.lua`(新)、`init.lua`、`util.lua`、`thread.lua`、`menus.lua`、`views.lua`、`thread_actions.lua`、`thread_tree.lua`、`merge_wizard.lua`、其余读配置模块、`tests/smoke.lua` | 中（~190 行） |
| **T02b** | `#40` | 新增零上层依赖的 L0 `lifecycle.lua`，由 L4 `init.lua` 作显式组合根编排（`thread.reset` 内含 `agent.stop_all`；严格隔离 `VimLeavePre` 与测试 `reset_all`） | `#61` | `lifecycle.lua`(新)、`init.lua`、`thread.lua`、`workspace.lua`、`tests/helpers.lua` | 中（~150 行） |

#### 阶段 1 — 测试夹具分批收敛（4 组测试文件 100% 互不重叠）

| ID | Issue | 任务 | `blocked-by` | 精确修改文件范围 | 复杂度预警 |
|---|---|---|---|---|---|
| **T03** | `#41` | 测试夹具收敛批 1：Workspace / Thread / Agent | `#40` | `tests/test_workspace.lua`、`tests/test_thread.lua`、`tests/test_agent.lua` | 低（~150 行） |
| **T04** | `#42` | 测试夹具收敛批 2：Comments / Comment Dock | `#40` | `tests/test_comments.lua`、`tests/test_comment_dock.lua` | 低（~140 行） |
| **T05** | `#43` | 测试夹具收敛批 3：Review / Merge | `#40` | `tests/test_review_relocate.lua`、`test_merge.lua` | 低（~160 行） |
| **T06** | `#44` | 测试夹具收敛批 4：Thread View / Keys-Nav / Tree | `#40` | `tests/test_thread_view.lua`、`tests/test_keys_nav_floats.lua`、`tests/test_thread_tree.lua` | 低（~170 行） |

#### 阶段 2 — 完整 `workspace` 门面、`workspace/` 纯搬迁与薄 `tab_session`（`#64 ∥ #46 ∥ #47` 三路零重叠）

| ID | Issue | 任务 | `blocked-by` | 精确修改文件范围 | 复杂度预警 |
|---|---|---|---|---|---|
| **T07a** | `#64` | 按 3.5 节补齐 29 项 `pide.workspace` 门面（新建无环纯 `workspace_source.lua` + 导出 `buffer_guard`/`close_all_stores`/`read_file`），一次性切完 10 个外部生产文件（不改 `merge.lua`，零冲突） | `#41–#44` | `workspace_source.lua`(新)、`workspace.lua`、`plugin/pide.lua`、`citations.lua`、`comment_store.lua`、`comment_dock.lua`、`comment_relocate.lua`、`review.lua`、`review_diff.lua`、`thread.lua`、`thread_runtime.lua` | 中（~200 行） |
| **T08** | `#46` | 新增薄 `tab_session.lua`（~80 行，`TabClosed` 协调 + `pide://` URI）；`fork_and_open` 迁入 `tabline`（同步改 `menus.lua`、`thread_tree.lua`）并清空 `smoke.lua` 域内回边白名单 | `#44,#61` | `tab_session.lua`(新)、`tabline.lua`、`views.lua`、`view_stack.lua`、`thread_actions.lua`、`menus.lua`、`thread_tree.lua`、`tests/smoke.lua`、`tests/test_thread_tree.lua` | 中（~170 行） |
| **T09** | `#47` | `merge` 内部深化：删 `merge_summary` 5 处重导出、分离 Pi/Template 双 adapter、提前拆出 `merge_core.lua` 防域内环，并将 `test_phase1_e2e` 对 `merge_summary`/`merge_wizard` 的调用一步切至 `merge`（使后续 `#53` 不碰 E2E） | `#43,#61` | `merge_core.lua`(新)、`merge.lua`、`merge_summary.lua`、`merge_wizard.lua`、`tests/test_merge.lua`、`tests/test_phase1_e2e.lua` | 中（~160 行） |
| **T07b** | `#45` | `workspace/` **100% 纯 `git mv` + 测试路径切口**（7 文件迁入 `lua/pide/workspace/`，`process.lua` 留 L0，`smoke.lua` 自动接管 `workspace` 规则 2 & 4b） | `#64,#46,#47` | `lua/pide/workspace/*`、`tests/test_{workspace,review_relocate,thread,thread_view,phase1_e2e}.lua` | 低（~90 行） |
| **T13** | `#51` | `nav` 与 `floats` 的 `TabClosed` 清理接入 `tab_session`（补充 `is_nav_open` 布尔查询） | `#46` | `nav.lua`、`floats.lua`、`tab_session.lua`、`tests/test_keys_nav_floats.lua` | 低（~110 行） |

#### 阶段 3A — 垂直轨 A：`thread` 与 `merge`（严格按 `#62 → #65 → #50 → #53` 顺序）

| ID | Issue | 任务 | `blocked-by` | 精确修改文件范围 | 复杂度预警 |
|---|---|---|---|---|---|
| **T12a** | `#62` | `thread` 边界整理（23 保留 + 4 新增 = 27 项）+ `run_ephemeral(opts)` 唯一结构化 `reason` 契约与 `command: string\|string[]` 兼容（路径不变） | `#45` | `thread.lua`、`thread_runtime.lua`、`buffers.lua`、`thread_tree.lua`、`tests/test_{thread,thread_tree,thread_view}.lua` | 中高（~230 行） |
| **T15a** | `#65` | `merge` 跨层切口（**在 `#50` 前执行**）：`merge_summary` 切 `thread.run_ephemeral` 并精确映射 `reason`→既有 `fallback_reason` 文案、`merge_collect` 切 `workspace.extract_citations`、`merge_core` 切 `workspace.is_read_only` | `#47,#62` | `merge_core.lua`、`merge_summary.lua`、`merge_collect.lua`、`tests/test_merge.lua` | 低（~130 行） |
| **T12b** | `#50` | `thread/` **100% 纯 `git mv` + 测试切口**（8 文件迁入 `lua/pide/thread/`，`agent.lua`→`transport_pi.lua`，将 `test_merge:1291` 的 `agent.spawn` 单测迁入 `test_agent.lua`） | `#65` | `lua/pide/thread/*`、`tests/test_{agent,thread,thread_tree,merge}.lua` | 低（~100 行） |
| **T15b** | `#53` | `merge/` **100% 纯 `git mv` + 路径替换**（7 文件迁入 `lua/pide/merge/`，切 `keys`/`menus`/`plugin` 与 `test_merge`；`smoke.lua` 自动接管 `merge`） | `#50` | `lua/pide/merge/*`、`keys.lua`、`menus.lua`、`plugin/pide.lua`、`tests/test_merge.lua` | 低（~100 行） |

#### 阶段 3B — 垂直轨 B：`comments` 与 `review`（与轨 A 零共享文件并行！）

| ID | Issue | 任务 | `blocked-by` | 精确修改文件范围 | 复杂度预警 |
|---|---|---|---|---|---|
| **T10** | `#48` | `comments` 内部解环深化：拆出 `comment_state.lua`（`dispatch->relocate->state->store`），删 `set_inflight_checker`/`set_relocate_hook` 与 4 处透传，扩充 `comments` 门面（路径不变） | `#45` | `comment_state.lua`(新)、`comments.lua`、`comment_dispatch.lua`、`comment_relocate.lua`、`comment_{anchors,float,dock}.lua`、`tests/test_{comments,comment_dock}.lua` | 中（~190 行） |
| **T11** | `#49` | `review` 内部深化与**会话状态完全私有化**：提纯 `plan_layout`、新建 `review_session.lua` 内联 `review_format` 并隐藏内部状态表、接 `tab_session.on_tab_closed`、保留 `not st.suspended` `diffopt` 恢复语义（路径不变） | `#45,#51` | `review_session.lua`(新)、`review.lua`、`review_diff.lua`、删 `review_layout.lua` 与 `review_format.lua`、`tests/test_{review_relocate,phase1_e2e}.lua` | 中高（~250 行） |
| **T14** | `#52` | `review/` **100% 纯 `git mv` + 路径替换**（3 文件迁入 `lua/pide/review/`；`smoke.lua` 自动接管 `review` 封装） | `#49` | `lua/pide/review/*`、`tests/test_review_relocate.lua` | 低（~80 行） |
| **T17a** | `#63` | 一次性 `comments.configure({ open_review_comment = ... })` **存入 `comment_state.lua`**（`dock -> state` 单向读取，防回指 `comments/init`），并将 `review/diff.lua` 切至 `comments.refresh_anchors` | `#48,#52` | `init.lua`、`comments.lua`、`comment_state.lua`、`comment_dock.lua`、`lua/pide/review/diff.lua`、`tests/test_{comment_dock,review_relocate}.lua` | 低（~100 行） |
| **T17b** | `#55` | `comments/` **100% 纯 `git mv` + 路径替换**（11 文件迁入 `lua/pide/comments/`，切外部入口与测试；`smoke.lua` 自动接管 `comments`） | `#53,#63` | `lua/pide/comments/*`、`init.lua`、`keys.lua`、`plugin/pide.lua`、`tests/helpers.lua`、`tests/test_{comments,comment_dock,review_relocate,phase1_e2e}.lua` | 低（~120 行） |

*(注：`#55` 增加 `#53` 前置以串行修改共享 L4 入口文件 `keys.lua` / `plugin/pide.lua` / `test_phase1_e2e.lua`，彻底杜绝轨 A 与轨 B 尾段冲突。)*

#### 阶段 4 & 5 — `ui` 汇合收口、6 域封口与终验

| ID | Issue | 任务 | `blocked-by` | 精确修改文件范围 | 复杂度预警 |
|---|---|---|---|---|---|
| **T18** | `#56` | 按 4.6 契约表扩充完整 `lua/pide/ui.lua`（48 个公开签名，内部动作走叶子 `ui_actions` 零回指），消 `set_comments_winbar_provider`、收敛具名 `%!`/`%@` 入口并切全部外部生产调用 | `#51,#55` | `ui.lua`、`ui_actions.lua`、`views.lua`、`tabline.lua`、`init.lua`、`keys.lua`、`menus.lua`、`plugin/pide.lua`、`comments/*`、`review/*`、`merge/*` | 中（~170 行） |
| **T19** | `#57` | `ui/` **100% 纯 `git mv` + 测试切口**（含 `ui_actions.lua`→`ui/actions.lua`，切剩余 ~94 处测试体内引用，在 `smoke.lua` 开启 `ASSERT_ALL_6_DOMAINS_CLOSED = true` 永久零豁免！） | `#56` | `lua/pide/ui/*`、`tests/smoke.lua`、剩余测试文件 | 中（~160 行） |
| **T22** | `#60` | 多次串行全量复测、`PERF_METRICS`/耗时波动对比、ADR-0001..0005 复核、同步 `README.md`/`doc/pide.txt`/`AGENTS.md`（不拆 `docs/`）并删除本临时计划文档 | `#57` | `README.md`、`doc/pide.txt`、`AGENTS.md`、删 `doc/plans/pide-architecture-and-layout-plan.md` | 低（~60 行） |

> **T19 测试引用口径说明（基于 `main@44da14b` 脚本实测）**：
> 基线全量 `tests/*.lua` 对 11 个 UI 内部模块的 `require` 共 **166 处（10 文件）**：`tests/helpers.lua` 占 **8 处**（由 `#40` 消化），9 个 `test_*.lua` 顶部 setup 占 **64 处**（由 `#41–#44` 消化），留给 `#57` 的测试体内调用为 **94 处（8–9 文件）**，届时以 `#39` 审计脚本实时输出为准。

#### 架构收口后可选后续项（非关键路径，均不阻塞 `#60`）

| ID | Issue | `blocked-by` | 说明 |
|---|---|---|---|
| **T20** | `#58` | `#57` | `test_thread_view` vs `test_perf_transcript` 断言正交化（待 `#60` 完成后视实测维护/耗时收益按需推进） |
| **T21** | `#59` | `#57` | `test_phase1_e2e` 长闭环拆解与故障定位收口（待 `#60` 完成后按需推进，不拉长架构主线） |
| **T16** | `#54` | `#50` | `thread` 可选 `InMemoryTransport` 测试替身评估（绝不替代真实进程与 `mock_pi.py` 协议测试） |

### 6.4 每步验收标准与标签规约（Definition of Done）

- **执行准入与 `ready-for-agent` 标签规约**：按 `AGENTS.md` 原生 `blocked-by` 依赖判定（`blocked_by == 0` 且无 assignee 才可认领）；**仅对当前已解阻塞（`blocked_by == 0`）的任务挂载 `ready-for-agent` 标签**（初始仅 `#39` 挂载），前序任务合入关闭后再为新解阻塞节点挂标，防止外部自动化提前误拾取。
- **计划文档 Git 跟踪规约**：按 `AGENTS.md` 约定，本工作计划在执行期间纳入 Git 跟踪（`git-tracked`），并与 Issues 保持一致，在 `#60` 终验闭环时正式删除。
- 每个 Issue 独立 worktree + 独立 PR；纯目录搬迁 PR（`#45`/`#50`/`#52`/`#53`/`#55`/`#57`）严禁混入行为或结构重写；合入前通过双轴 `/mattpocock-skills:code-review`。
- `make test`（含 `smoke.lua` 四规则跨域+域内守卫）与 `make check`（`luacheck` 0 warnings/errors + `stylua --check`）100% 全绿；`:helptags doc/` 通过。

---

## 7. 推荐起步顺序

1. **唯一起点 `#39`（T01）**：先单独执行 `#39`（当前唯一挂载 `ready-for-agent` 的无阻塞入口），固化串行基线、全仓审计清单、删除 `pide-phase1-final-plan.md` 并上线 `smoke.lua` 4a/4b 分离静态守卫与正反向扫描单测夹具。
2. **串行地基 `#61` → `#40`**：`#39` 合入后依次执行 `#61`（L0 `config` + 叶子 `ui_actions` + 极薄 `ui.configure_actions` + 清空 L4 白名单）与 `#40`（L0 `lifecycle` + L4 `init.lua` 组合根）。
3. **正交推进至 `#60`**：展开阶段 1（`#41–#44` 四路正交夹具）→ 阶段 2（`#64 ∥ #46 ∥ #47` → `#45 ∥ #51`）→ 阶段 3 双垂直业务轨（轨 A `#62 → #65 → #50 → #53` ∥ 轨 B `#48 ∥ #49 → #52 → #63` → `#55`）→ 阶段 4 `ui` 收口封口（`#56 → #57`）→ 阶段 5 终验删临时计划（`#60`）。
