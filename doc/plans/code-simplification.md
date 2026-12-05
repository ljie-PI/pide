# Code Simplification Plan

基线：`main@3c965e0` — 生产代码 `19,724` 行（`lua/` + `plugin/`，58 文件），测试代码 `12,511` 行（`tests/`）。

目标：**保留全部核心用户功能**（Workspaces/Worktrees、双 Buffer Thread、Fork/Tree、Handoff Merge、Code/Diff Comments、`:PideReview`、`<leader>a` 快捷键）和 L0–L4 封闭域架构，通过三条主线消除重复代码、过度设计的 UI 机制与极端边缘防御。

---

## 1. 公共原语抽取（Track 1：去重 & 压平 TUI 样板）

所有新增原语严格遵守 `tests/arch_guard.lua` 层次：通用与事件原语放 L0（`lua/pide/util.lua` 或新增 L0 模块并登记 `arch_guard.lua`）；UI 原语放 L2 `lua/pide/ui/`，内部子模块直接依赖叶子模块，上层 `comments/`、`review/`、`merge/` 经 `pide.ui` 门面调用。

### 1.1 L0 事件与通用原语

| 原语 | 解决的重复实现 | 涉及模块 |
| --- | --- | --- |
| `util.new_emitter()` (`on`/`emit`/`clear`) | 手写 11 处 `on_*`/`emit_*` 监听列表、快照迭代、`pcall` 和 18 处逆序 `table.remove` 退订循环 | `workspace/buffer_guard`, `thread/init`, `ui/tab_session`, `ui/tabline`, `ui/buffers`, `ui/nav`, `comments/state`, `comments/dock`, `comments/dispatch` |
| `util.new_disposables()` (`add`/`augroup`/`clear`) | 8+ 个模块重复手写 `ensure_hooks`、多枚 `*_unsub` 局部变量及 `reset()` 逐项清理 | `ui/nav`, `ui/views`, `ui/view_stack`, `ui/tabline`, `comments/dock`, `comments/relocate`, `comments/dispatch`, `review/init` |
| 窗口/buffer/字符串小工具 | `is_valid_win_in_tab`(5x)、`is_floating_win`(3x)、`non_empty`(4x)、`clamp`(4x)、`click_seg`(5x)、`write_readonly_lines`(9x)、`safe_close_win`/`safe_delete_buf`(25x)、字符串截断（`thread_tree.snippet` / `merge/collect.compact_text` 合并至 `util.truncate_display_width`） | 全库 15+ 文件 |

### 1.2 L2 公共 UI 原语（`ui/panel.lua` + `ui/list.lua`）

| 原语 | 解决的重复实现 | 涉及模块 |
| --- | --- | --- |
| `ui/panel.lua`：`create_scratch_buf`、`open_dock`/`close_dock`/`toggle_dock`、`capture_win_opts`/`restore_win_opts`、`bind_buf_keys` | 6 处重复 `buftype="nofile"` scratch 缓冲初始化；3 套重复的侧边/底部 Dock 生命周期（焦点保存恢复、`winfixbuf`/`pide_panel` 设置、`TabClosed` 清理、toggle 事件）；8 处重复的 `keymap.set` 绑定样板 | `ui/nav`（Left Nav + Queue Shelf）, `comments/dock`（Right Dock）, `ui/view_stack`, `ui/floats`, `ui/buffers`, `ui/thread_tree`, `comments/float`, `merge/wizard`, `review/diff`, `review/init` |
| `ui/list.lua`：统一可选列表视图（行/多行 span 渲染、ID 选中态保持、`j`/`k`/`<Down>`/`<Up>` 导航、可选 extmark 行高亮） | 5 套手写 `move_row` / `move_selection` / 光标夹紧逻辑 | `ui/nav`, `ui/floats`（picker）, `ui/thread_tree`, `comments/dock`, `merge/wizard` |
| 域内样板收敛 | `comments/state.lua` 合并重复的 in-flight 查询/清理与字段校验模板；`merge/core.lua` 合并多余的 `normalize_validation` / `validate_target` 透传层 | `comments/state`, `merge/core` |

---

## 2. 过度复杂的 UI 功能清单与简化方案（Track 2）

保留核心用户能力，去掉不成比例的交互复杂度：

| # | 模块与当前规模 | 过度复杂点 | 简化方案（保留核心功能） | 预计净减 |
| --- | --- | --- | --- | ---: |
| U1 | `review/session.lua` (1,388L) + `diff.lua` (399L) + `init.lua` (510L) | ① 递归遍历 `vim.fn.winlayout()` 树（~220L）算列宽/列数并在宽屏开 Dock 时强关 Left Nav；② 独立窄屏单栏模式 + 手算 `+/-/~` extmark 渲染与刷新；③ 跨 `view_stack` 的 `suspend/resume` + `pre_dock_open` + 后台延迟刷新 | 仅保留标准 Neovim `:diffthis` 宽屏双栏（或窄终端简单切单栏不自绘 `+/-/~` extmark），删除 `winlayout()` 树计算器、自动关 Nav 逻辑与 `suspend/resume` 挂起恢复（打开 Tree/Merge 时关闭 Review 即可） | ~850L |
| U2 | `merge/wizard.lua` (679L) + `wizard_format.lua` (245L) | 把“选源 Thread → 选目标 Workspace → 预览编辑交接摘要”做成 3 步状态机专用 TUI + 嵌套两层 `open_input` 浮窗 + 每步独立光标/渲染器 | 基于 `ui/list` + `ui/floats` 收敛为“多选源 Thread →（跨 ws 时 picker 选目标）→ 摘要预览确认”，去掉 3 步状态机和独立格式层 | ~320L |
| U3 | `ui/view_stack.lua` (550L) | 支持任意深度模态视图嵌套压栈（Diff → Tree → Merge → 逐层 Pop）+ `discarded_by_tab` 延迟清理机制 + 10 项 `win_opts` 手工快照还原 | 简化为单层特殊视图覆盖（打开新特殊视图替换当前特殊视图，退出直接恢复原 code/Thread 窗口），去掉多帧栈和 `discarded_by_tab` | ~240L |
| U4 | `ui/thread_tree.lua` (560L) | 展开最多 20 条不可 Fork 的历史消息节点 + 4 行内联 `[preview]` 块 | 仅展示 Thread 父子谱系节点与单行状态摘要（复用 `ui/list`），去掉无效历史消息展开与多行 preview | ~220L |
| U5 | `keys.lua` (348L) | 为无超时 `<leader>a` 弹窗手写 150+ 个按键拦截映射（ASCII 33–126、`<C-a..z>`、`<F1..12>` 等）+ 额外 `vim.on_key` 监听 + `WinLeave` 撤防状态机 | 直接注册标准 `<leader>a<key>` normal/visual 键位（兼容 `which-key.nvim`），如需内置引导用极简 `getcharstr()` 或 `ui/floats` picker，移除 150+ 拦截表与 `vim.on_key` | ~200L |
| U6 | `comments/float.lua` (553L) + `format.lua` (197L) | follow-up 模式同时打开并联动定位两个堆叠浮窗（只读 History 浮窗 + 可编辑 Editor 浮窗 + 矮屏防重叠几何算术） | 合并为单浮窗交互（查看态看历史、`e` 打开单编辑浮窗），去掉双浮窗联动与复杂堆叠几何计算 | ~200L |
| U7 | `ui/views.lua` (577L) + `ui/buffers.lua` (523L) | ① Thread winbar 三档宽/中/窄动态芯片像素裁剪算法（~150L）；② Transcript 500 行分段向上懒加载 + `winsaveview` 补偿 + 跨模块 >2k 行 TS 降级事件与 `fold` 保存恢复 | ① Winbar 改为固定简洁格式（单行截断）；② 保留 40ms 流式节流和超阈值直接 `treesitter.stop`，去掉 500 行分段懒加载和跨模块 TS 降级事件链 | ~280L |

---

## 3. 极端边缘防御性编程清单（Track 3：需逐项确认容错/兼容取舍）

以下条目涉及容错或兼容性权衡，须作者确认后再执行：

| # | 模块与当前规模 | 当前极端防御行为 | 简化方案 | 风险与取舍 | 预计净减 |
| --- | --- | --- | --- | --- | ---: |
| D1 | `workspace/lock.lua` (280L) + `fs.lua` (87L) | staging 文件 + `fs_link` 硬链接 + 目录 `fsync` + 32 代一次性 `lock.reclaim.<nonce>.<gen>` 争用文件 + `ps lstart/pgid/zombie` 校验 + 扫盘清理死进程残留 | 改用简单 PID 锁文件（`uv.fs_open("wx")` + `uv.kill(pid, 0)` 判活，死 PID 直接 unlink 重试），或直接用 POSIX `flock` | 放弃极端并发 SIGKILL 瞬间双进程抢锁竞争与同 PID 秒级复用防护 | ~210L |
| D2 | `process.lua` (208L) + `thread/{init,store}.lua` 进程元数据 | 启动时 `ps` 采集 `pgid`/`lstart` 持久化到 `.pide/threads.json`，重启后做 `host/pid/pgid/lstart/zombie` 五重校验后杀孤儿进程组 | 仅保留当前会话 `VimLeavePre` / `stop()` 停掉本实例拉起的子进程组，去掉 `ps` `read_info`/`inspect_live` 与跨重启孤儿查杀 | Neovim 被 `SIGKILL` 强杀后残留的 Pi 子进程不再由下次启动自动清理 | ~120L |
| D3 | `workspace/buffer_guard.lua` (368L) | `BufReadPost/BufWritePost/BufNewFile` 全量读盘算 `sha256` 快照 + 临时 `FileChangedShell` augroup 绕过 `noautoread` + 同秒 mtime 回退 + 独立 `BufNewFile` augroup 防 W13 + 跨 Tab 后台刷新 | 保留“绝不覆盖脏 `[+]` buffer、刷新干净 buffer”核心语义，去掉全盘 `sha256` 快照、双 augroup 和同秒 mtime 特判（干净 buffer 直接 `checktime` / `:edit!`） | 极端同秒同字节外部修改且未触发 mtime 变化时需手动 `:e` | ~240L |
| D4 | `comments/relocate.lua` (550L) | 保存整文件 `basis` 快照；两阶段重定位（阶段 1 `vim.text.diff` 偏移 + 重复块校验；阶段 2 全文唯一匹配 + `basis` 历史重复防孪生劫持）+ 150ms 手动 debounce | 简化为单阶段：实时编辑依赖 Neovim 原生 extmark 漂移，重载/发送前用一次 `vim.text.diff` hunk 偏移 + 精确 quote 校验，不匹配即标 `outdated` | 大幅重写周围代码但未改引用行时更容易标 `outdated`（仍保留原文 snapshot 可发送） | ~320L |
| D5 | `comments/state.lua` + `dispatch.lua` + `protocol.lua` + `thread/queue.lua` | 4 维并行状态（`persisted` × `confirmation` × `in_flight` × `selected`）+ `batch_id` + 先乐观落盘再 4 路径（withdraw/stop/interrupt/compact）双栈回滚 + 专用 UTF-8 分隔符防截断 | 发送前先入队/调用 RPC 成功再改态（消除“先落盘失败再回滚”），合并 `in_flight` 状态字段，4 路径收口为统一“取消排队即恢复待发” | 极端中途崩溃时个别已发出评论可能仍停留在 `draft` 态（可重发） | ~450L |
| D6 | `merge/collect.lua` (411L) + `merge/format.lua` (319L) | 411 行正则引用/工具细节/计划项全量提取 + 319 行 7 段式固定标题校验与确定性 Markdown 模板兜底 | Pi 合成失败时降级为极简摘要（源 Thread 标题 + 最近消息 + 未解决评论，~80L），去掉 7 段强标题正则校验与工具细节抓取 | Pi 不可用时的兜底交接内容更简略 | ~480L |
| D7 | 全库散落防御（`pcall`、内部参数校验） | 159 处 `pcall` 中大量包裹已前置 `is_valid` 校验的 API；内部模块重复校验 `type(x)` / `VALID_*` | 删除冗余 `pcall` 和内部重复参数防御，仅在外部 I/O、JSON 解析、用户回调边界保留 `pcall` | 内部 bug 更早暴露（fail-fast），不再静默吞错 | ~350L |

> 注：测试侧 `tests/arch_guard.lua`（891L）还保留了历史目录迁移遗留表（`FLAT_ALIASES`、`PRE_DEEPEN_SUB_TO_INIT`、`DOMAIN_RULE_4B_SENTINELS`），可顺手清理约 250–300 行。

---

## 4. 代码缩减预估（按文件组无重复核算）

| 文件组 | 现状 | Track 1（公共原语） | Track 2（UI 简化） | Track 3（去极端防御） | 预计净变 | 预计结果 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 新增公共原语（`util` 扩展 + `ui/panel` + `ui/list`） | 0 | +350 | 0 | 0 | +350 | 350 |
| `review/`（`session`, `init`, `diff`） | 2,297 | -120 | -850 | -80 | -1,050 | 1,247 |
| `comments/dock` + `dock_format` | 861 | -300 | -50 | 0 | -350 | 511 |
| `comments/float` + `format` | 750 | -120 | -200 | 0 | -320 | 430 |
| `comments/state` + `dispatch` + `protocol` + `store` | 2,082 | -200 | 0 | -450 | -650 | 1,432 |
| `comments/relocate` | 550 | -30 | 0 | -320 | -350 | 200 |
| `ui/nav` | 459 | -220 | 0 | 0 | -220 | 239 |
| `ui/floats` | 417 | -130 | 0 | 0 | -130 | 287 |
| `ui/thread_tree` | 560 | -100 | -220 | 0 | -320 | 240 |
| `ui/view_stack` | 550 | -60 | -240 | 0 | -300 | 250 |
| `ui/views` + `buffers` + `tabline` + `tab_session` | 1,918 | -250 | -280 | -60 | -590 | 1,328 |
| `merge/wizard` + `wizard_format` | 924 | -150 | -320 | 0 | -470 | 454 |
| `merge/collect` + `format` + `core` | 1,252 | -80 | 0 | -480 | -560 | 692 |
| `workspace/lock` + `fs` + `process` | 575 | -20 | 0 | -300 | -320 | 255 |
| `workspace/buffer_guard` + `storage` + `init` | 1,289 | -80 | 0 | -280 | -360 | 929 |
| `thread/`（全部 8 文件） | 2,859 | -180 | 0 | -200 | -380 | 2,479 |
| `keys.lua` | 348 | -30 | -200 | 0 | -230 | 118 |
| 其余 18 文件 | 2,033 | -50 | 0 | 0 | -50 | 1,983 |
| **生产代码合计（`lua/` + `plugin/`）** | **19,724** | **-1,770** | **-2,360** | **-2,170** | **-6,300 (-31.9%)** | **~13,424** |

- **生产代码保守–目标区间**：净减少 **5,200–7,000 行（27%–36%）**，从 **19,724 行 → ~12,700–14,500 行**。
  - 仅做 **Track 1**（纯去重、零行为变化）：减少 **~1,500–1,900 行（~9%）**。
  - 做 **Track 1 + Track 2**（去重 + UI 简化）：减少 **~3,800–4,400 行（~21%）**。
  - 全部 **Track 1 + 2 + 3**：减少 **~5,200–7,000 行（~32%）**。
- **测试代码同步瘦身**：去除被删 UI 分支与极端边缘用例 + 清理 `arch_guard.lua` 迁移遗留，预计额外减少 **2,500–3,500 行**（`12,511` → `~9,000–10,000` 行）。
- **全仓总计**：`32,235` 行 → `~22,000–24,500` 行（整体缩减 ~25%–32%）。

---

## 5. 执行顺序与待确认清单

### 建议分阶段拆 Issue 执行

1. **Phase 1（Track 1 — 纯重构，零功能/容错变化）**：
   - T1a：L0 抽取 `emitter` / `disposables` / 通用窗口与字符串 helper，全库替换。
   - T1b：L2 抽取 `ui/panel.lua` + `ui/list.lua` 并更新 `arch_guard.lua`，重构 `nav` / `dock` / `floats` / `thread_tree` / `wizard`。
   - 验收：`make check` 与 `make test` 全量零修改通过。
2. **Phase 2（Track 2 — UI 简化）**：
   - 按 `U1`（Review）→ `U5`（Keys）→ `U3+U4`（ViewStack/Tree）→ `U2`（Merge Wizard）→ `U6+U7`（Comment Float / Views+Buffers）拆分独立 Issue，同步更新 `README.md`、`doc/pide.txt` 与对应测试。
3. **Phase 3（Track 3 — 极端边缘防御清理）**：
   - 按确认后的 `D1–D7` 逐项实施，更新对应测试并清理 `tests/arch_guard.lua` 旧迁移表。

### 待作者确认项（Decision Sign-off）

请在拆 Issue 前确认以下边界（可按编号勾选保留/删除）：

- **UI 简化**：`U1`（是否保留窄屏无 extmark 退化，还是只保留宽屏 `:diffthis`？）、`U2`、`U3`、`U4`、`U5`（`<leader>a` 是否改标准 Neovim 键位，依赖用户自己的 `which-key` 或轻量 picker？）、`U6`、`U7`（是否去掉 500 行懒加载？）。
- **容错/兼容边界**：`D1`（简单 PID 锁 vs `flock`？）、`D2`（是否放弃重启自动杀孤儿 Pi？）、`D3`、`D4`、`D5`、`D6`、`D7`。
