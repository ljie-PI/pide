# 测试体系单元测试化重构与 Windows CI 提速计划

**基线**　`eb942b4`（CI Run `50874184191` / `50863537670`）。源码 144 文件（62,296 可执行字节码行、4,126 函数）；测试 26 套件（973 个 `test()` 用例 + `tests/smoke.lua` + `tests/test_perf_transcript.lua`，共 ~56.0k 行）。

**目标**
1. 解除测试层对 `<domain>/init.lua` 的强制封闭约束，生产代码（`lua/`、`plugin/`）的封闭域与层级 DAG 保持不变。
2. 将测试结构从“重型场景/集成测试主导（89.3%）”重构为“纯单元测试为主 + 精简集成/端到端测试兜底”，每个 `test()` 只验证单一行为或单一分支。
3. 修复 `tests/test_util_paths.lua` 在 Windows 上触发 SMB 超时的缺陷，并大幅削减测试中的 `git` 进程启动和无意义的壁钟 `delay_ms` 等待，显著缩短 Windows / macOS / Linux 三端 CI 耗时。

---

## 1. 基线数据

### 1.1 覆盖率（LuaJIT `jit.off()` + `debug.sethook("cl")` 全量实测）

- **总可执行行覆盖率**：53,248 / 62,296（**85.48%**），无 0% 文件。
- **总函数覆盖率**：3,772 / 4,126（**91.42%**）。
- **主要真实缺口（排除 `lua/pide/process.lua` 57.4% 中的 Windows/macOS 平台条件分支）**：
  - `plugin/pide.lua`（61.3%）：14/36 个 `:Pide*` 用户命令未经过命令分发层测试。
  - `lua/pide/pr/preflight.lua`（65.0%，函数 100%）：大量 checklist 组合分支未做分支单测。
  - `lua/pide/thread/queue_reconcile.lua`（68.8%，函数 50.0%）：`was_dropped_before_clear`（被 `queue_ops.lua:1279` 调用）及其两个辅助函数 0% 覆盖。
  - `lua/pide/thread/step_commit_git.lua`（70.9%，函数 100%）：git 归因边缘错误路径。
  - 交互式 UI 回调闭包：`review/run_ui.lua`（62.3%）、`ui/attachments.lua`（63.6%）、`pr/delivery.lua`（72.7%）、`pr/investigate.lua`（74.6%）、`ui/subagent_create.lua`（76.9%）、`menus.lua`（78.1%）。

### 1.2 用例形态与三端 CI 耗时

- **用例分层（973 个 `test()`）**：纯内存/Buffer 单元测试仅 **104 个（10.7%）**（其中简洁单行为单测 84 个，占 8.6%）；Workspace/Git/FS/子进程集成测试 **869 个（89.3%）**。
- **粒度失控**：验证断言（排除 `local x = assert(...)`）中位 8 个、P90 19 个、最大 57 个；展开复合 `assert(a and b ...)` 后有效逻辑检查中位 **10 个**、P90 **25 个**、最大 **69 个**；**214 个（22.0%）** 属于重型用例（≥15 验证断言或 ≥25 逻辑检查或 ≥100 行），**96 个（9.9%）** 为极重型；**768 个（78.9%）** 含复合 `and` 断言。
- **三端 CI 总耗时（串行 `tests/run.lua`）**：
  - Linux (`ubuntu-latest`): **164.1s**（2.7 min）
  - macOS (`macos-latest`): **311.3s**（5.2 min，1.9x）
  - Windows (`windows-latest`): **877.8s**（14.6 min，5.35x）
  - 对比：纯内存单测 `tests/test_ui_list.lua` 与 `tests/test_util_primitives.lua` 在**三端均为 0.0–0.1s**。

---

## 2. 关键问题根因分析

### 2.1 为什么已有 `AGENTS.md` 规范，仍持续产生“一测多行为”的大杂烩用例？

虽然 `AGENTS.md` 每次会话都会加载，但历史与结构性因素共同导致了持续漂移：

1. **早期 `AGENTS.md` 曾明文鼓励合并用例**：在 `2026-12-05`（commit `22cd072` / PR #93）之前，`AGENTS.md` 的原文为 *"When modifying existing behavior—especially when extending an existing branch or feature—update existing test cases rather than adding new ones; always check whether an existing test can be updated before adding a new case."* 早期测试（`test_comment_dock.lua`、`test_comments.lua`、`test_review_relocate.lua` 等）即按旧规则写成。
2. **软性散文存在语义张力，且无机械门禁**：新版 `AGENTS.md` 同时写了 *"Keep tests concise and focused; never add redundant cases... Update existing test cases when modifying existing behavior"* 与 *"do not merge unrelated behaviors into a single test"*，但没有量化边界。只要多个子场景属于“同一功能”（如 `subagents` 的 6 种隔离降级条件、`remove_queue_item` 的 6 种业务回滚、甚至 PR #302 `eb942b4` 把 git fixture 配置检查折进 twin-repo 测试），Agent 会合理化为“related behaviors”。反观 `arch_guard.lua`、`luacheck`、`stylua` 等进入 `make check`/`make test` 的硬门禁，执行率是 100%。
3. **`[rule2-test]` 抬高了单用例成本，倒逼按 AC 写重型场景测试**：因为测试被禁止直接 `require` 90+ 个内部纯子模块，每写一个独立 `test()` 都要搭一套 `with_workspace`（7 次 `git`）+ `mock_pi`。测试自然按 Issue 的 Acceptance Criteria 逐条写成端到端大场景（例如 `test_subagents.lua:5452` 308 行一次测完 D31/D32 的 7 种 run 状态），并把多个场景塞进同一个 `with_workspace` 以平摊夹具开销。
4. **长上下文稀释与就近模仿（In-context Imitation）**：`AGENTS.md` 位于上下文开头，而写测试发生在编码会话末端；此时上下文中刚读过的大段现有测试代码（动辄 100–200 行、30+ 断言）对生成风格的牵引力远大于前文一条抽象散文规范。

**防回退措施（全部纳入执行工单）**：
- **TR-01（[#303](https://github.com/ljie-PI/pide/issues/303)）重写 `AGENTS.md` `### Tests` 消除语义张力**：明确区分“修改同一行为的既有契约时更新原用例”与“新增任何功能/分支/降级/错误路径必须独立新写 `test()`”；明确禁止把同一功能的多个子场景（如 6 种降级条件或 6 种回滚路径）合并进一个用例；明确“纯逻辑直测子模块，禁止为纯逻辑起 `with_workspace` / `git` / `mock_pi`”。
- **TR-01（[#303](https://github.com/ljie-PI/pide/issues/303)）与 TR-17（[#319](https://github.com/ljie-PI/pide/issues/319)）落地机械门禁 `tests/suite_guard.lua`（接入 `tests/smoke.lua`）**：静态扫描全部 `tests/test_*.lua`，像 `arch_guard.lua` 一样硬拦截三类违规：
  1. 单 `test()` 行数超限（纯单测 ≤ 50 行，集成测试 ≤ 100 行）；
  2. 单 `test()` 验证断言/有效逻辑检查超限（验证断言 ≤ 12，展开 `and` 后逻辑检查 ≤ 18）；
  3. 禁止新增多条件复合 `assert(a and b and ...)`（要求拆行或使用独立断言辅助）。
  - 重构期间采用 **Ratchet（棘轮）基线白名单**：仅允许尚未重构的旧文件临时登记在白名单内，禁止任何新增/已重构文件越界；每完成一个域迁移工单（`TR-06`–`TR-16`）即移除对应白名单，`TR-17` 清零白名单实现永久防回退。
- **TR-03（[#305](https://github.com/ljie-PI/pide/issues/305)）+ 域迁移（`TR-06`–`TR-16`）全量重构**：解除 `[rule2-test]` 降低单测成本 + 种子仓库拷贝降低集成夹具成本 + 全量拆解历史遗留的 214 个重型/96 个极重型用例，消除“满屏大杂烩”的就近模仿引力。

---

### 2.2 为什么 Windows 运行 `git` 慢，以及为什么全套测试启动了 ~16,000+ 次 `git`？

#### 为什么 Windows 运行 `git.exe` 慢（约 42–50ms/次，Linux 约 2–4ms/次）
1. **进程创建模型**：Linux `fork+exec` 基于写时复制非常轻量；Windows `CreateProcessW` 需完整构建内核进程对象、映射 DLL 并执行 `DllMain`。
2. **Git for Windows 的 MSYS2/MinGW 运行时**：每次调用 `git.exe` 都伴随 MinGW/CRT 初始化与路径/环境变量转换层。
3. **NTFS 小文件元数据 + Windows Defender 实时扫描**：`git init`/`add`/`commit` 在 `.git/` 下频繁读写松散小文件与锁文件，在 GitHub `windows-latest` Runner 上每次新进程与新文件落盘都会被 Defender 过滤驱动同步拦截检查。
4. **结果**：Windows 套件耗时与 `git` 启动次数几乎呈严格线性正比（约 **42–50ms / 次**），例如 5 个 PR 测试文件（0 个 python，gh 全 mock）共跑 **4,637 次 `git`**，在 Linux 只需 **19.0s**，在 Windows 高达 **212.3s（3.5 分钟）**。

#### 为什么运行了 ~16,000+ 次 `git`？（精确用例数与调用点归因）

最重的 Top 8 套件一共只有 **499 个 `test()` 用例**，却跑了 **11,263–11,951 次 `git`**（视后台异步 `git_cache` 刷新时序而定），**平均单个测试用例要起 22.6 次 `git`**：

| 套件 | 用例数 | `git` 次数 | 平均 `git`/测 | Windows | Linux |
|---|---:|---:|---:|---:|---:|
| `tests/test_plans.lua` | 104 | 2,909 | **28.0** | 130.9s | 16.3s |
| `tests/test_review.lua` | 74 | 2,155 | **29.1** | 98.6s | 13.1s |
| `tests/test_pr.lua` | 46 | 1,582 | **34.4** | 65.5s | 6.0s |
| `tests/test_pr_delivery.lua` | 30 | 993 | **33.1** | 44.9s | 3.7s |
| `tests/test_subagents.lua` | 117 | 975 | 8.3 | 94.0s | 22.2s |
| `tests/test_pr_status.lua` | 43 | 923 | **21.5** | 44.5s | 4.5s |
| `tests/test_workspace.lua` | 70 | 863 | 12.3 | 53.2s | 5.8s |
| `tests/test_pr_lifecycle.lua` | 15 | 863 | **57.5** | 42.7s | 3.4s |
| **Top 8 合计** | **499** | **11,263** | **22.6** | **574.3s** | **75.0s** |

单个测试竟能跑到 30–127 次 `git`（例如 `tests/test_pr_lifecycle.lua` 的 `sync_base detects post-fetch drift...` 单测就起了 **127 次 `git`**，Windows 单测耗时 >6s），原因集中在四类：

| 来源分类 | Top 8 套件次数 | 占比 | 具体调用点 |
|---|---:|---:|---|
| **1. 测试夹具建库与 git 准备** | 2,541 | 21.3% | `tests/helpers.lua:28`（2,427 次）：每次 `make_git_repo` 起 `init`+`add`+`commit`（全套 ~730 仓库）及测试内 `checkout -b`/`commit` |
| **2. `workspace.open_default` 固定开销** | 3,456 | 28.9% | 每个**空 `with_workspace()`** 自动起 **7 个 `git`**：`make_git_repo` 3 次 + `workspace/init.lua:117` (`rev-parse --show-toplevel ...`, 632 次) + `workspace/init.lua:155` (`rev-parse HEAD --abbrev-ref HEAD`, 631 次) + `workspace/storage.lua:78` (`rev-parse --git-path info/exclude`, 631 次) + `process.lua:509` 后台异步 `git --no-optional-locks status`（1,340 次，打开/保存/切 tab 均触发） |
| **3. 生产热路径细粒度重复调用 `git`** | ~3,000+ | ~25% | 最典型：`lua/pide/pr/preflight.lua` **单次 `preflight()` 起 ~18 次 `git`**，其中为了检查 6 个状态标记文件（`MERGE_HEAD`/`REVERT_HEAD`/`CHERRY_PICK_HEAD`/`BISECT_LOG`/`rebase-merge`/`rebase-apply`）分别起了 **6 次 `git rev-parse --git-path`**（单测调 6 次 `preflight` 光这一项就起 36 次 `git.exe`！），而实际上 1 次 `--git-dir` + 6 次 `uv.fs_stat` 即可；`step_commit_git.lua` 与 `review/refs.lua` 也有多次可合并的独立 `rev-parse` |
| **4. 纯逻辑/状态机测试被迫走真实 git** | ~2,900+ | ~25% | `pr/status`（badge 渲染起 41 次 git 分支仓库）、`pr/preflight`、`pr/delivery`、`thread/step_commit` 规则校验、`review/refs` 与 `subagents/workspace_select` 本可纯内存单测，却全部跑在真实 git 仓库上 |

---

### 2.3 `delay_ms` 是否必要？Linux / macOS / Windows 上是否一致？

1. **三端是否一致**：**完全一致。** 全仓 93 处 `delay_ms`（静态累加 **64.73s**）全部为硬编码常数，无任何平台分支，在 Linux、macOS、Windows 上均由 `tests/mock_pi.py` 通过 `time.sleep` / `abort_event.wait(delay_ms / 1000.0)` 真实壁钟休眠。且为防止慢 CI 竞态出现了恶性膨胀（例如 PR #297 将 `test_plans.lua` 两处 `350/400ms` 调大到 `1200ms`，`test_comment_dock.lua:661` 硬编码 `3000ms`，`test_thread.lua` 多处 `1200–2500ms`），三端一起买单。
2. **是否必要**：**超过 90% 完全不必要。** 按用途精确分类：
   - **保持首轮 `is_streaming=true` 以便排队后正常跑完（62 处，合计 59.07s，占 91.3%）**：之所以没用 `HOLD:`，是因为 `tests/mock_pi.py:956` 的 `HOLD:` 只能通过 `abort` 结束（走中止路径并影响队列），缺少**确定性放行（release/gate）**机制。只要给 `mock_pi.py` 增加确定性门闩（测试在入队并断言完中间态后立即通知放行首轮正常结束），这 **59 秒纯死等可在三端直接降到毫秒级**，并彻底消除定时竞态 flake。
   - **Tool 执行中途抢占/流式时序（23 处，4.35s）**：大部分同样可由事件门闩（收到 `tool_execution_start` 后发 steer 再放行）或纯单测驱动，无需硬编码 sleep。
   - **模拟异步晚拒/故障延迟（8 处，1.31s）**：仅保留极少数真正验证异步顺序/超时的短延迟（20–50ms 级）。

---

### 2.4 Windows 隐藏缺陷：`tests/test_util_paths.lua` 0 进程耗时 5.7s

- **现象**：Linux 0.1s、macOS 0.1s、Windows **5.7s（慢 57 倍）**，全文件 0 个子进程。
- **根因**：`lua/pide/util.lua:79` 的 `M.normalize_path_for(path, is_win)` 对规范化后的字符串无条件调用 `uv.fs_realpath(expanded)`。`tests/test_util_paths.lua` 对 3 个虚构 UNC 路径调用了它（L52 `\\server\share\a.lua`、L53 `\\server\\share\a.lua`、L71 `resolve_path_for(..., "//srv/sh/a.lua", true)`）。在 Windows 上 `uv_fs_realpath` 触发真实 Win32 SMB/NetBIOS 主机解析，每次阻塞约 **1.8–2.0s** 直到超时返回 `ERROR_BAD_NETPATH`（3 × ~1.9s ≈ 5.7s）。
- **修复方案**：
  1. `lua/pide/util.lua`：`M.normalize_path_for(path, is_win, realpath_fn)` 与 `M.resolve_path_for(base, raw_path, is_win, realpath_fn)` 增加可选的 `realpath_fn` 依赖注入（默认 `uv.fs_realpath`，生产调用 `M.normalize_path` / `M.resolve_path` 行为 100% 不变；当跨平台模拟 `is_win ~= M.is_windows()` 且未显式传入 `realpath_fn` 时也可直接跳过宿主机 `fs_realpath`）。
  2. `tests/test_util_paths.lua`：纯路径规范化单测传入确定性内存 `realpath_fn`（同时补齐命中 symlink `realpath` 的纯单测分支），并将原 26 断言大用例按函数拆为独立单测。预期 Windows 耗时 **5.7s → 0.1s**。

---

## 3. 架构规则调整与测试设计规范

### 3.1 去掉测试层的封闭域限制
- **`tests/arch_guard.lua`**：移除 `[rule2-test]`（`check_test_file` 与 `WHITEBOX_TEST_ALLOWLIST`）及相关自测；保留生产代码（`lua/` 与 `plugin/`）全部 4 条架构护栏（层级 DAG、封闭域、子模块禁止自引 `init.lua`、域内无环、`v:lua` 门面限制）100% 不变。
- **`AGENTS.md`**：删除 *"Tests call `<domain>/init.lua` only, except the white-box allowlist..."*，明确新的测试分层与粒度约定：
  - **单元测试（首选）**：直接 `require` 目标子模块（或域门面的纯函数），纯内存/轻量 buffer 构造输入，无临时目录、无真实 `git`、无 `mock_pi` 子进程；**一个 `test()` 只验证一个行为/分支**，聚焦关键断言（避免用 `and` 串联无关断言）。
  - **集成/端到端测试（少量聚焦）**：用于验证真实文件系统原子落盘、多进程锁竞争、真实 git worktree/step commit、Pi JSONL RPC 进程生命周期与跨模块关键主链路；同样按单一场景拆分，不把多个独立故障/回滚场景堆在同一个 `test()` 中。
  - **文件组织**：按主题拆分过大的测试文件（`tests/test_<domain>_<topic>.lua` 或纯单测独立文件），由 `tests/run.lua` 自动发现。

---

## 4. 分阶段执行计划（GitHub Issues）

工单按 Expand（`TR-01`–`TR-05`）→ Migrate（`TR-06`–`TR-16`）→ Contract（`TR-17`）发布在 GitHub，原生 `--blocked-by` 阻塞关系以 GitHub Issue 为准。

| 工单 | 阶段 | 直接前置 | 主题 | Issue |
|---|---|---|---|---|
| **TR-01** | Expand | — | 解除测试层封闭域限制、重写 `AGENTS.md` 并上线 `suite_guard` 棘轮门禁 | [#303](https://github.com/ljie-PI/pide/issues/303) |
| **TR-02** | Expand | — | 修复 Windows 假 UNC 路径触发 SMB 超时并拆分 `test_util_paths` | [#304](https://github.com/ljie-PI/pide/issues/304) |
| **TR-03** | Expand | — | 升级测试基础设施（断言辅助、`new_suite`、只读 Git 种子仓库拷贝） | [#305](https://github.com/ljie-PI/pide/issues/305) |
| **TR-04** | Expand | — | 为 `mock_pi` 增加确定性 Gate 放行机制以替代 `delay_ms` 死等 | [#306](https://github.com/ljie-PI/pide/issues/306) |
| **TR-05** | Expand | — | 合并 `pr.preflight` 与 `workspace.open_default` 生产热路径冗余 `git` 调用 | [#307](https://github.com/ljie-PI/pide/issues/307) |
| **TR-06** | Migrate | TR-01, TR-03, TR-05 | `pr` 域测试单元测试化重构与 `preflight` 分支矩阵补全 | [#308](https://github.com/ljie-PI/pide/issues/308) |
| **TR-07** | Migrate | TR-01, TR-03 | `background` 域测试拆分与单元测试化重构 | [#309](https://github.com/ljie-PI/pide/issues/309) |
| **TR-08** | Migrate | TR-01, TR-03, TR-04 | `comments` 域测试拆分、纯单测化与 #301 时序等待修复 | [#310](https://github.com/ljie-PI/pide/issues/310) |
| **TR-09** | Migrate | TR-01, TR-03, TR-04 | `subagents` 域测试拆分与单元测试化重构 | [#311](https://github.com/ljie-PI/pide/issues/311) |
| **TR-10** | Migrate | TR-01, TR-03, TR-04 | `plans`（Plan 转换与 Step Commit）测试拆分与单元测试化重构 | [#312](https://github.com/ljie-PI/pide/issues/312) |
| **TR-11** | Migrate | TR-01, TR-03, TR-04 | `thread` 核心队列与运行时测试拆分、`queue_reconcile` 缺口补齐与 `delay_ms` 清零 | [#313](https://github.com/ljie-PI/pide/issues/313) |
| **TR-12** | Migrate | TR-01, TR-03, TR-04 | `thread_tree` 与 `thread_view` 测试拆分与纯单测化 | [#314](https://github.com/ljie-PI/pide/issues/314) |
| **TR-13** | Migrate | TR-01, TR-03, TR-04 | `review` 域测试拆分与单元测试化重构 | [#315](https://github.com/ljie-PI/pide/issues/315) |
| **TR-14** | Migrate | TR-01, TR-03, TR-04 | `merge` 域测试拆分与单元测试化重构 | [#316](https://github.com/ljie-PI/pide/issues/316) |
| **TR-15** | Migrate | TR-01, TR-03, TR-05 | `workspace` 域测试拆分与单元测试化重构 | [#317](https://github.com/ljie-PI/pide/issues/317) |
| **TR-16** | Migrate | TR-01, TR-03, TR-04 | `ui`、`keys/menus`、`extension_ui`、`agent` 与 `plugin` 命令层测试重构 | [#318](https://github.com/ljie-PI/pide/issues/318) |
| **TR-17** | Contract | TR-02, TR-06–TR-16 | 清零 `suite_guard` 棘轮白名单、覆盖率与三端 CI 性能验收并清理计划文档 | [#319](https://github.com/ljie-PI/pide/issues/319) |

---

## 5. 验收标准

- **架构与门禁**：`make check` 零警告零错误；`tests/smoke.lua` 对 `lua/` 与 `plugin/` 的架构护栏全通过，且 `tests/suite_guard.lua` 白名单清零后全通过。
- **用例风格**：单用例只测单一行为/分支；纯计算/校验/解析/格式化逻辑全部为 0-git / 0-subprocess 纯单元测试；原 96 个极重型多行为用例全部拆解（保留少量边界清晰的端到端主链路用例）；不再新增多条件复合 `assert(a and b and c)`。
- **覆盖率**：总可执行行覆盖率 ≥ 86%，函数覆盖率 ≥ 92%；`queue_reconcile.lua`、`pr/preflight.lua`、`plugin/pide.lua` 缺口补齐。
- **性能**：`tests/test_util_paths.lua` 在 Windows 上 ≤ 0.5s；`git` 进程总启动次数较基线（~16,000+）下降 ≥ 50%；非必要 `delay_ms` 累加从 64.73s 降至 < 5s；三端 CI 全绿。
