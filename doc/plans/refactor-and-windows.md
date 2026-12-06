# Refactor & Windows Support Plan

基线：`main@22cd072` — 生产代码 `19,724` 行（`lua/` + `plugin/`，58 文件），测试代码 `7,926` 行（`tests/`，16 文件）。

目标：保留全部核心用户功能、UI 交互与 L0–L4 封闭域架构，分模块完成三类改动：

1. **公共原语去重**（零行为变化）：抽取 L0 事件/生命周期/路径/工具原语，以及 L2 `ui/panel` + `ui/list` 样板原语。
2. **极端防御清理**：移除不成比例的锁抢占、进程元数据持久化、全盘 sha256 快照、双阶段重定位、先落盘再回滚状态机、7 段正则兜底与冗余 `pcall`。
3. **Windows 支持**：消除 `ps` / 进程组信号 / 硬链接 / 目录 `fsync` / `/` 路径硬编码 / `pi.cmd` 解析差异，并建立 `windows-latest` CI。

---

## 0. Hand-off 协议（执行前先读）

- **状态**：全部工作包已定（决策见 §2，作者可推翻），无待确认阻塞项。
- **Ticket 粒度**：§4 的每个 ID 对应一个 GitHub issue + 一个 PR，标题前缀 `[<ID>]`。ID 是工作包 ID，**与仓库既有 milestone 标签 `M0`–`M6` 无关，不要给 issue 打 milestone 标签**。
- **每个 ticket 的 DoD**：
  1. `make check`（luacheck + stylua）零告警；
  2. `make test` 全绿；需要改测试的 ticket 必须在同一 PR 内改完（"零行为变化"的 ticket 不得修改任何测试断言）；
  3. 新增/移动模块时，同 PR 更新 `tests/arch_guard.lua` 的 `KNOWN_MODULES` / `ALLOWED_INTRA_EDGES`；
  4. 受影响文档（`AGENTS.md` 架构描述、`README.md`、`doc/pide.txt`）同 PR 更新；
  5. Windows-only 逻辑必须以**纯函数 + 平台注入**暴露，并附能在 Linux 跑的单测（否则 Linux CI 永远不覆盖该分支）。
- **并行与文件所有权**：依赖边已按"同一时间只有一个 ticket 改同一个热点文件"设定（`lua/pide/util.lua`、`lua/pide/ui/init.lua`、`lua/pide/comments/state.lua`、`tests/arch_guard.lua`），不要绕过依赖边并行开 PR。
- **提交规范**：conventional commits（`refactor(ui): …` / `feat(process): …` / `test(workspace): …` / `docs(plan): …`），一个 ticket 一个 PR。
- **Windows 验证手段**：只有 CI（`windows-latest`）。M9b 之前该 job 为 `continue-on-error: true`（允许红，用于早拿信号）；M9b 之后所有 PR 必须保持它绿。
- **阻塞关系**：用 GitHub 原生 issue dependencies 表达（`gh issue create --blocked-by …`）。

---

## 1. 工作包与依赖图

```mermaid
flowchart LR
    M0["M0: 跨平台 runner<br/>+ windows CI(允许红)"]
    M1a["M1a: 路径原语<br/>+ 上层收口 + citation"]
    M3a["M3a: 跨平台进程层"]
    M3b["M3b: PID 锁<br/>+ 进程元数据清理"]
    M9a["M9a: 测试套件<br/>Windows 可移植性"]
    M9b["M9b: health + 文档<br/>+ CI 转必需"]
    M1b0["M1b-0: 事件/清理/helper<br/>原语落地(expand)"]
    M1bA["M1b-A: 迁移 workspace+thread"]
    M1bB["M1b-B: 迁移 ui"]
    M1bC["M1b-C: 迁移 comments+review+merge"]
    M1bZ["M1b-Z: 收尾删除残留"]
    M2a["M2a: ui/panel"]
    M2b["M2b: ui/list"]
    M5["M5: buffer_guard 简化"]
    M6a["M6a: comments 重定位"]
    M6b["M6b: comments 发送状态机"]
    M7["M7: merge 兜底简化"]
    M8a["M8a: pcall 清理 L0+L1"]
    M8b["M8b: pcall 清理 L2"]
    M8c["M8c: pcall 清理 L3+L4"]

    M1a --> M1b0
    M1b0 --> M1bA
    M1b0 --> M1bB
    M1b0 --> M1bC
    M1bA --> M1bZ
    M1bB --> M1bZ
    M1bC --> M1bZ
    M3a --> M3b
    M1a --> M9a
    M1a --> M7
    M1bB --> M2a
    M2a --> M2b
    M1a --> M5
    M1bA --> M5
    M1bC --> M6a
    M6a --> M6b
    M1bZ --> M8a
    M5 --> M8a
    M6b --> M8a
    M1bZ --> M8b
    M2b --> M8b
    M6a --> M8b
    M6b --> M8b
    M1bZ --> M8c
    M2b --> M8c
    M7 --> M8c
    M0 --> M9b
    M1a --> M9b
    M3a --> M9b
    M3b --> M9b
    M9a --> M9b
```

---

## 2. 已定决策（作者可推翻）

| # | 决策 | 理由 / 备选 |
| --- | --- | --- |
| D1 | **`.cmd`/`.bat` 包装走 `vim.uv.spawn` + `verbatim = true` + `hide = true`，命令行自建**；POSIX 与 `.exe` 继续用 `vim.system` | libuv `quote_cmd_arg` 用 MSVC 风格 `\"` 转义，cmd.exe 不认；`cmd /s` 又会剥掉命令行首尾引号。`vim.system` 不暴露 `verbatim`，只能绕过。备选（单字符串 + `vim.system`）仅当所有参数无空格/引号/元字符时安全，不采用 |
| D2 | **放弃跨重启孤儿 Pi 清理与 32 代抢锁**，锁协议改为 `wx` 原子创建 + `is_pid_alive` 判活 | 原机制依赖 `ps`，Windows 无解；代价是 Neovim 被 `SIGKILL` 后残留 Pi 进程需手动清理 |
| D3 | **M5 / M6 / M7 / M8 全部纳入本轮**；M8 按层拆 M8a / M8b / M8c | 目标是 Windows + 精简；M8 依赖边随范围调整 |
| D4 | **M2 串行**：M2a `panel` → M2b `list` | 共改 `ui/init.lua` 与 `tests/arch_guard.lua` |
| D5 | **Windows 边界**：仅原生 Windows（PowerShell / cmd + Git for Windows + Node/npm `pi.cmd`），WSL 视为 Linux | — |
| D6 | **M6a 保留整文件 `basis` 作为 diff 基准**；实时漂移改用 extmark；删除第二阶段"全文唯一 quote 匹配"与 150ms debounce | 计划原文"去掉 basis"与"用 `vim.text.diff` hunk 偏移"自相矛盾（没有 basis 就没有 diff 基准），故保留 basis、只去掉实时重算与落盘 |
| D7 | **M5 保留 `run_scoped_checktime`（`FileChangedShell` + `vim.v.fcs_choice = "reload"`）与 `pide_unwritten_new` → `:edit!` 分支**；只删 sha256 快照与同秒 mtime 兜底 | 该 handler 是 `noautoread` 下强制非交互刷新的机制本身，不是"绕过"；删掉会弹 W11/W12 或静默不刷新 |
| D8 | **事件原语退订语义统一为"删除全部匹配"**；`emit` = 监听器快照 + 每监听器 `pcall`；`ui/tab_session` 的 `active` 延迟退订用包装保留 | 现网实现不一致：`thread/init.lua` 只删第一个匹配，其余 `on_*` 删全部；`thread/init`、`ui/tabline`、`ui/buffers` 遍历 live list（无快照），改快照属已知微行为变化（仅当监听器在 emit 期间增删监听器时可见），需在 PR 描述声明并补单测；`ui/tab_session` 必须在 `on` 外包一层 `active` 标志，退订时置 `false` 并从 emitter 移除，dispatch 跳过 `active == false` 的条目 |
| D9 | **路径原语只在 Windows 分支做 `\`→`/` 与盘符大写**；`path_eq` 要求入参已 `normalize_path` | POSIX 下 `a\b.lua` 是合法文件名，无条件替换会破坏它；`path_eq` 在循环里调用，不能内部再 realpath |
| D10 | **`windows-latest` job 先 `continue-on-error`（M0），M9b 转必需** | 先拿平台信号，再动大范围重构 |
| D11 | **原 M4（上层路径收口 + citation）并入 M1a** | 与路径原语同批改同一批文件，拆开必冲突 |

---

## 3. 工作包明细

### M0 · 跨平台测试 runner + Windows CI（允许红）

- **依赖**：无
- **交付**：`make test` 不再依赖 POSIX shell 循环；`windows-latest` 上每 PR 都会跑测试（允许失败，用于拿信号）。
- **改动范围**：
  - 新增 `tests/run.lua`：以 `vim.system({ vim.v.progpath, "--headless", "-u", "tests/minimal_init.lua", "-l", <file> })` 逐个跑 `tests/smoke.lua` 与 `tests/test_*.lua`（保持每文件独立进程），汇总失败并以非 0 退出码结束。
  - `Makefile` 的 `test` 目标改为 `nvim --headless -u tests/minimal_init.lua -l tests/run.lua`。
  - `.github/workflows/ci.yml` 增加 `windows-latest` job：`actions/checkout@v4` → 安装 Neovim（`rhysd/action-setup-vim@v1` + `neovim: true`；该 action 在 Windows 不可用时改为下载 `nvim-win64.zip` 并加入 `PATH`）→ 跑 `tests/run.lua`；`continue-on-error: true`；只跑测试，不跑 `make check`（luacheck/stylua 仍只在 ubuntu）。
- **验收**：Linux 与 Windows 上 `tests/run.lua` 行为一致（同样的文件集合、同样的失败退出码）；`make test` 仍全绿。

### M1a · L0 跨平台路径原语 + 上层路径收口 + Citation 兼容

- **依赖**：无
- **交付**：Windows 风格路径（`C:\repo\a.lua`、`src\foo.lua`、UNC）在 workspace / thread / ui 全链路可用，且不破坏 POSIX 行为。
- **契约（`lua/pide/util.lua`）**：
  ```lua
  ---@param path string
  ---@return string  -- POSIX：行为不变；Windows：realpath 或 :p 展开后 `\`→`/`、折叠重复 `/`
  ---                -- （保留 UNC 开头 `//` 与盘符根 `C:/`）、剥离尾斜杠（保留 `/` 与 `C:/`）、盘符字母大写
  function M.normalize_path(path)

  ---@param p string
  ---@return boolean  -- true：`/` 开头、`//` 开头（UNC）；Windows 额外识别 `^[A-Za-z]:[/\\]`
  function M.is_abs_path(p)

  ---@param a string  -- 必须已 normalize_path
  ---@param b string  -- 必须已 normalize_path
  ---@return boolean  -- Windows：大小写不敏感；其他平台：严格相等
  function M.path_eq(a, b)

  ---@param base string
  ---@param raw_path string|nil
  ---@return string|nil  -- raw_path 为空返回 nil；绝对路径原样规范化，否则 base .. "/" .. raw_path
  function M.resolve_path(base, raw_path)

  ---@param real_path string  -- 已规范化
  ---@param real_root string  -- 已规范化
  ---@return boolean  -- Windows：大小写不敏感前缀比较；保留 `real_root == "/"` 分支
  function M.is_normalized_path_within(real_path, real_root)
  ```
  `is_path_within(path, root)` = `is_normalized_path_within(normalize_path(path), normalize_path(root))`，签名不变。
- **改动范围**：
  - `util.lua`：按上述契约实现；`normalize_path` 的 `\`→`/` **仅 Windows 分支**。
  - 大小写不敏感落点（必须覆盖，否则盘符/目录大小写差异静默失配）：`workspace/buffer_guard.lua` `build_target_matcher` 的 `path_set` 改为规范化 + Windows 小写键、`open_file_safely` 的窗口复用比较；`workspace/source.lua` `find_loaded_file_buf` 的字符串相等改 `util.path_eq`；`workspace/init.lua` `find_workspace_for_path` 经 `is_path_within` 自动受益、`find_by_root` 的根相等比较改 `util.path_eq`；`review/session.lua` `find_file_index` 的两侧均为 git/realpath 实际大小写的仓库相对路径，维持 `==`。
  - 上层收口（原 M4）：`workspace/source.lua:19/:34/:122/:178`、`workspace/init.lua:528`、`thread/runtime.lua:145`、`ui/selection_ask.lua:25-31` 改调 `util.is_abs_path` / `util.normalize_path` / `util.resolve_path` / `workspace.relative_path`。
  - Citation：`workspace/source.lua:57` 正则 `([%w%._/%-]+):(%d+):?(%d*)` 不含 `\` 与 `:`，需扩为可匹配 Windows 路径并保留 `:42` 的 `find("://")` URI 过滤。**必须命中**：`C:\repo\a.lua:10:4`、`src\foo.lua:12`；**必须不命中**：`http://x:80`、`12:30`、磁盘上不存在的无分隔符 `foo:12`。
  - 去重：`ui/citations.lua:6-12` 的 `resolve_candidate_path` 与 `source.lua:33-39` 重复，统一改调 `util.resolve_path`（注意语义变化：`util.resolve_path` 会 realpath、空输入返回 nil，`ui/citations.lua` 的 `vim.fn.filereadable` 校验保留在解析结果上）。
- **验收**：`make check` + `make test` 通过；新增纯函数单测（`normalize_path` / `is_abs_path` / `path_eq` / `is_normalized_path_within`，通过平台注入覆盖 Windows 分支：盘符大小写、UNC、反斜杠、尾斜杠、`C:/` 根）+ Windows 风格 citation 与 `relative_path` 单测；既有 POSIX 断言零修改。

### M3a · 跨平台进程层（spawn / stop / 判活 / 命令解析）

- **依赖**：无
- **交付**：Pi 子进程在 Windows 上可启动、可主动停止、Neovim 退出时自动清理；`pi.cmd` 可解析；不再依赖 `ps`。
- **契约（`lua/pide/process.lua`）**：
  ```lua
  ---@param ok boolean|nil
  ---@param err_name string|nil
  ---@return boolean alive  -- ok → true；err_name ∈ { "EPERM", "EACCES" } → true；其余 false
  function M.classify_probe(ok, err_name)      -- 纯函数，Linux 可测

  ---@param pid integer
  ---@return boolean  -- uv.kill(pid, 0) + classify_probe
  function M.is_pid_alive(pid)

  ---@param path string     -- 绝对 .cmd/.bat 路径
  ---@param args string[]
  ---@return string         -- cmd.exe /d /s /c ""<path>" <arg>..."，arg 按 cmd 规则加引号并 `^` 转义 % & < > ^ | ( ) !
  function M.build_cmd_shim(path, args)       -- 纯函数，Linux 可测

  ---@class PideSpawnPlan
  ---@field argv string[]       -- 交给 spawn 的 argv
  ---@field verbatim boolean    -- Windows .cmd/.bat 包装时为 true（走 uv.spawn verbatim）
  ---@field display string      -- health 展示用的最终命令行

  ---@param cmd string[]
  ---@return PideSpawnPlan|nil, string|nil
  function M.resolve_command(cmd)
  -- POSIX / .exe：argv 原样（校验 vim.fn.executable）
  -- Windows：exepath(cmd[1])；为空则依次试 exepath(cmd[1] .. ".cmd") / ".bat"；
  --          命中 .cmd/.bat → argv = { "cmd.exe", "/d", "/s", "/c", <shim 字符串> }，verbatim = true

  ---@param plan PideSpawnPlan
  ---@param opts table
  ---@return table|nil handle, string|nil err
  function M.spawn(plan, opts)   -- 原 spawn_detached；handle 去掉 start_time，POSIX 下 pgid = pid，保留 pid/host/exited/exit_code/exit_signal/sys
  ```
- **改动范围**：
  - 删除 `kill_verified_orphan` 及其全部调用（`thread/init.lua` `restore_workspace` 的孤儿杀块；`process_meta_for` 改为返回 `nil`，字段清理由 M3b 完成）。**保留** `read_info` / `inspect_live`（`workspace/lock.lua` 仍依赖，M3b 随锁重写一并删除）与 POSIX 组 kill 内部 helper（`is_group_alive` / `signal_group` / `escalate_group_kill`，可内联进新 `stop`）。
  - `spawn_detached` 重命名为 `spawn`、`stop_group` 重命名为 `stop`，更新 `thread/transport_pi.lua` 与测试中的引用。POSIX：保持 `detach = true` + 进程组 kill，且 `handle.pgid = handle.pid`（`detach` 使子进程成为组长，不再调 `read_info` 取 pgid/start_time）。Windows：**不设 `detach`**（libuv 为非 detached 子进程建独立 Job Object，`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` → Neovim 退出即杀整树；`detach` 会走 `DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP` 且不进 Job Object → 留孤儿）。
  - `verbatim = true` 时用 `vim.uv.spawn` 并自建 stdio 管道 + `hide = true`，返回与 `vim.SystemObj` 兼容的薄封装（`write` / `wait` / `kill` / `pid`），使 `thread/transport_pi.lua` 无需改动调用形态。
  - Windows 主动 `stop()`：先 `taskkill /T /F /PID <pid>`（必须在直接子进程仍存在时执行——libuv 的 Job Object 带 `SILENT_BREAKAWAY_OK`，孙进程不加入 Job，`handle:kill()` 只杀直接子进程；`taskkill /T` 沿父子链杀整棵树）→ 关 stdin（`sys:write(nil)`）→ `vim.wait(term_ms, exited)` → 未退出则 `kill("sigkill")` 兜底 → `sys:wait(wait_ms)`；Neovim 退出时 libuv 关闭 Job 句柄清理直接子进程，其余进程随 stdin EOF 退出。
  - `thread/transport_pi.lua`：`spawn` 的存在性检查改为基于 `resolve_command` 结果；删除 `Client:process_meta()`；`build_command` 不变。
- **验收**：`make check` + `make test` 通过；纯函数单测放 `tests/test_agent.lua`（`classify_probe` 覆盖 `ok` / `EPERM` / `EACCES` / `ESRCH`；`build_cmd_shim` 覆盖带空格路径、带空格参数、元字符参数；`resolve_command` 用注入的 `exepath` 覆盖 `.cmd` 命中；`pide.process` 是 L0 模块，测试 require 它无需 whitebox 豁免）；移除 `tests/test_agent.lua`（`:26` / `:154`）与 `tests/test_thread.lua`（`:237` / `:490`）中的 `kill_verified_orphan` 清理调用（用例本体保留，改写归 M3b），并同步 `test_thread.lua` 中对 `process.stop_group` 的替身引用。

### M3b · 跨平台 PID 锁与进程元数据清理

- **依赖**：M3a
- **交付**：workspace 锁在 Windows 上可用；`.pide/threads.json` 不再持久化进程元数据；不再有硬链接 / 目录 fsync / 32 代抢锁。
- **锁协议（`lua/pide/workspace/lock.lua`，必须按此实现）**：
  ```lua
  -- payload = { pid = vim.fn.getpid(), host = process.hostname(), nonce = util.unique_token() }
  acquire(pide_dir):
    mkdir(pide_dir, "p")
    for attempt = 1, 3:
      fd, err = uv.fs_open(lock_path, "wx", 384)      -- 原子创建
      if fd: write(vim.json.encode(payload)); fsync; close; return handle
      if err ~= "EEXIST": return error("failed to create lockfile: " .. err)
      state, owner = probe(lock_path)
      if state == "alive" or state == "foreign": return locked(reason)
      if state == "stale": uv.fs_unlink(lock_path)   -- ENOENT 忽略（他人已删）
      if state == "corrupt":
        -- 只在文件足够旧时才判定为崩溃残留，避免读到写入中的半截 payload
        if now - mtime(lock_path) < 5s: vim.wait(50); continue
        uv.fs_unlink(lock_path)
    return error("lock contention")

  probe(lock_path):  -- "absent" | "alive" | "foreign" | "stale" | "corrupt"
    data = read_json(lock_path)
    if type(data) ~= "table" or not positive_int(data.pid) or data.nonce == "": return "corrupt"
    if data.host ~= process.hostname(): return "foreign"
    return process.is_pid_alive(data.pid) and "alive" or "stale"

  release(handle):
    data = read_json(lock_path)
    if data and data.nonce == handle.payload.nonce: uv.fs_unlink(lock_path)
  ```
  - 删除 `try_create_lock_file` 的 staging + `uv.fs_link`、`claim_reclaim_slot`、`reclaim_stale_lock`、`sweep_stale_artifacts`（及其 `workspace/storage.lua:292` 调用）、`is_transient_artifact_name`、`is_truncated_dead_stage`，以及 `process.read_info` / `inspect_live`（锁重写后无调用方，随本 PR 从 `process.lua` 删除）。
  - `classify_lock` 保留 `corrupt` / `foreign` 语义，`format_reason` 文案保持可读。
- **`workspace/fs.lua`**：删除 `fsync_dir`（含 `write_file_atomic` 中的调用）；`uv.fs_rename` 补短退避重试（3 次，10/30/90ms），覆盖 `EPERM`（Windows `ERROR_ACCESS_DENIED`）与 `EBUSY`（`ERROR_SHARING_VIOLATION` / `ERROR_LOCK_VIOLATION`）。
- **进程元数据**：删除 `thread/store.lua` `serialize` 的 `running_process`、`thread/init.lua` 的 `process_meta_for` 与 `restore_workspace` 中的 `kill_verified_orphan` 调用、`save_workspace*` 的 `get_proc_meta` 参数。
- **验收**：更新 `tests/test_workspace.lua`（去掉硬编码 POSIX `pgid` 锁测试与 reclaim/stage 断言，改为 `wx` + `is_pid_alive` 语义）与 `tests/test_thread.lua`（`:237` / `:490` 依赖持久化 `running_process` 的重启/孤儿用例）；新增锁判活单测（alive / stale / foreign / corrupt-fresh / corrupt-old / EEXIST 竞争）；`make check` + `make test` 通过。

### M9a · 测试套件 Windows 可移植性

- **依赖**：M1a
- **交付**：现有测试套件在原生 Windows 上可跑（不依赖 POSIX 专有命令与行尾假设）。
- **改动范围**：
  - `python3` 硬编码 10 处（`tests/helpers.lua:344`、`tests/test_merge.lua:449` / `:832`、`tests/test_thread.lua:302` / `:499` / `:601` / `:636` / `:655`、`tests/test_thread_tree.lua:381`）→ 统一走 `helpers` 探测出的 `python3` / `python` 命令常量。
  - `tests/test_thread.lua` 的 `write_argv_capture_wrapper`（`:576-590`，shebang + `uv.fs_chmod 0755` 后直接 spawn）→ 改为 `python -u wrapper.py` 形式（wrapper 只做 argv 捕获 + `os.execv`）。
  - `tests/test_thread.lua:646` 的 `command = { "false" }` → 换成跨平台必然失败的命令（`python -c "import sys; sys.exit(1)"`）。
  - `tests/mock_pi.py:270` 的 `subprocess.Popen(["sleep", "30"])` → `[sys.executable, "-c", "import time; time.sleep(30)"]`。
  - `tests/helpers.lua` `make_git_repo` 增加 `git config core.autocrlf false`（Git for Windows 默认 `true` → 工作区 CRLF，影响 basis/quote 快照与 diff 断言）。
  - `tests/helpers.lua` 的 `make_external_temp_dir` / `cleanup_nvim` 路径比较改走 `util.normalize_path` / `util.path_eq`。
  - 已验证无需改动：`vim.system{ text = true }` 归一 CRLF；`transport_pi.feed_stdout_chunk` 已剥尾 `\r`；`mock_pi.py` 以 `-u` + 文本模式读写 stdio。
- **验收**：`make test` 在 Linux 仍全绿；`windows-latest` job 的失败数显著下降（剩余失败应全部来自 M1a/M3a/M3b 未完成的部分）。

### M1b-0 · 事件 / 清理 / helper 原语落地（expand）

- **依赖**：M1a（同改 `lua/pide/util.lua`，串行）
- **交付**：`util.lua` 提供下列原语并有单测；**不改任何调用点**。
- **契约**：
  ```lua
  ---@class PideEmitter
  ---@field on fun(fn: fun(...)): fun()   -- 追加监听，返回退订函数（幂等，删除全部匹配）
  ---@field emit fun(...)                -- 对当前监听器快照顺序调用，每个监听器用 pcall 包裹（保留现有边界语义）
  ---@field clear fun()                  -- 清空全部监听器
  function M.new_emitter()

  ---@class PideDisposables
  ---@field add fun(fn: fun()|fun()[])   -- 登记清理函数
  ---@field dispose fun()                -- 逆序执行并清空，幂等
  function M.new_disposables()

  function M.is_valid_win_in_tab(win: integer|nil, tab: integer): boolean
  function M.is_floating_win(win: integer): boolean
  function M.non_empty(val: any): string|nil          -- 非空字符串 -> val，否则 nil（对齐 4 个迁移目标的 truthy 强转）
  function M.clamp(val: number, min_v: number, max_v: number): number
  function M.click_seg(mod: string, fn_name: string, arg: integer, text: string): string  -- 统一为 4 参（review/session.lua 现为 3 参）
  function M.write_readonly_lines(buf: integer, lines: string[])  -- 置 modifiable=false 后整缓冲写入，不改 buftype/filetype
  function M.safe_close_win(win: integer|nil)          -- 无效或 nil 则静默返回；有效则 nvim_win_close(win, true)（保留 pcall）
  function M.safe_delete_buf(buf: integer|nil)        -- 无效或 nil 则静默返回；有效则 nvim_buf_delete(buf, { force = true })（保留 pcall）
  ```
- **现有重复点（迁移目标清单）**：`is_valid_win_in_tab` 5 处（`review/session.lua:214`、`comments/dock.lua:51`、`ui/views.lua:30`、`ui/view_stack.lua:19`、`ui/nav.lua:53`）；`is_floating_win` 2 处（`review/session.lua:218`、`ui/views.lua:34`）；`non_empty` 4 处（`merge/core.lua:19`、`merge/synthesizer.lua:9`、`thread/runtime.lua:22`、`thread/init.lua:27`）；`clamp`（`ui/floats.lua:25`）；`click_seg` 2 处（`review/session.lua:127`、`ui/views.lua:110`）；`write_readonly_lines` 对应 12 处 `modifiable = false` + 整缓冲写入内联序列（`review/diff.lua:182`、`comments/{float,dock}`、`merge/wizard.lua:84`/`:646`、`ui/{buffers,floats,thread_tree,nav}`、`keys.lua:249`）；`safe_close_win` / `safe_delete_buf` 对应 17 处 `nvim_win_is_valid` / `nvim_buf_is_valid` + 关闭/删除内联序列。
- **验收**：新增 `util` 原语单测（emitter 退订幂等 + 全部匹配、emit 快照语义、disposables 逆序 + 幂等）；`make check` + `make test` 零修改通过。

### M1b-A / M1b-B / M1b-C · 原语迁移（按域分批）

- **依赖**：均依赖 M1b-0；A = `workspace/` + `thread/`（含 `lifecycle`、`process` 的监听器样板），B = `ui/`，C = `comments/` + `review/` + `merge/`
- **交付**：各域的 `on_*` / 逆序退订 / `ensure_hooks` / `*_unsub` / `reset()` 样板与重复 helper 全部改为调用 M1b-0 原语；对外门面签名不变。
- **要点**：12 处 `M.on_*` 定义（`comments/dock`、`comments/state`、`comments/dispatch`、`thread/init` ×3、`ui/buffers`、`ui/tabline` ×2、`ui/tab_session`、`ui/nav`、`workspace/buffer_guard`）与 11 处监听器/句柄列表逆序移除（`comments/dock:39`、`comments/state:1063`、`comments/dispatch:33`、`thread/init:644`、`ui/buffers:480`、`ui/tabline:650`/`:663`、`ui/tab_session:42`、`ui/nav:45`、`workspace/buffer_guard:19`、`ui/floats:30`）；`ensure_hooks` / `*_unsub` / `reset()` 样板见 `review/init.lua`、`comments/{dock,anchors,relocate,dispatch}.lua`（`float.lua` 不含此样板）、`workspace/buffer_guard.lua`。
- **验收**：`make check` + `make test` 零修改通过（纯替换）；每批 PR 不得跨域。

### M1b-Z · 原语收尾（contract）

- **依赖**：M1b-A、M1b-B、M1b-C
- **交付**：删除迁移后残留的重复 helper / 空壳监听器数组；全库校验无旧样板。
- **验收**：`grep` 口径下 12 处 `M.on_*` 全部走 `util.new_emitter`、11 处逆序移除全部消失、helper 重复点归零；`make check` + `make test` 通过。

### M2a · `ui/panel` 公共面板原语

- **依赖**：M1b-B
- **交付**：`lua/pide/ui/panel.lua` 收口 scratch buffer 初始化、Dock 生命周期与 buffer keymap 样板。
- **契约**：`create_scratch_buf(opts?) -> buf`、`open_dock(opts) / close_dock(handle) / toggle_dock(opts)`、`capture_win_opts(win) -> table` / `restore_win_opts(win, saved)`、`bind_buf_keys(buf, keys)`（`keys` 为 `{ { lhs, rhs, desc?, mode? } }`）。
- **范围**：6 处 scratch buffer 初始化（`review/diff.lua:168`、`comments/dock.lua:527`、`ui/buffers.lua:77`、`ui/floats.lua:84`、`ui/view_stack.lua:200`、`ui/nav.lua:88`）——**不含** `review/session.lua:860` 的 `nvim_create_buf(true, false)`（listed 非 scratch）；3 套 Dock 生命周期（`comments/dock`、`ui/nav`、`ui/floats`）；8 处 `keymap.set` 样板。经 `lua/pide/ui/init.lua` 暴露门面；在 `tests/arch_guard.lua` 的 `ALLOWED_INTRA_EDGES.ui` 登记 `panel` 叶子节点并为每个 require 它的子模块补边。
- **验收**：`make check` + `make test`（含架构守卫）零修改通过。

### M2b · `ui/list` 公共列表原语

- **依赖**：M2a
- **交付**：`lua/pide/ui/list.lua` 统一可选列表视图（单/多行 span 渲染、ID 选中态保持、`j`/`k`/`<Down>`/`<Up>` 导航、可选行高亮）。
- **范围**：5 套 `move_row` / `move_selection`（`comments/dock.lua:266`、`merge/wizard.lua:92` + `:112`、`ui/floats.lua:255`、`ui/thread_tree.lua:350`、`ui/nav.lua:99`）；`merge/wizard` 的两个 move 函数都要迁移（`move_step1` 与 `move_cursor_line`）。同样登记 `ALLOWED_INTRA_EDGES.ui` 的 `list` 节点。
- **验收**：`make check` + `make test` 零修改通过。

### M5 · `workspace/buffer_guard.lua` 简化

- **依赖**：M1a、M1b-A
- **交付**：保留"绝不覆盖脏 `[+]` buffer、刷新干净 buffer"语义；去掉全盘 sha256 快照与同秒 mtime 兜底。
- **范围**：删除 `disk_snapshots`、`read_disk_snapshot`、`snapshot_changed`、`record_buf_snapshot`、`BufReadPost/BufWritePost/BufNewFile` 快照 autocmd、`BufWipeout` 清理、`refresh_clean_buffer` 的 `prev_snapshot` 参数与同秒 mtime 的 `vim.fn.readfile` 兜底。**保留** `run_scoped_checktime`（`FileChangedShell` + `vim.v.fcs_choice = "reload"`）、`pide_unwritten_new` → `:edit!` 分支、`detect_unattached_dirty_conflict`、`open_file_safely`、`on_refresh`（改为 `util.new_emitter`）。干净 buffer 一律 `checktime`，`changedtick` 变化或内容不同即计入 `refreshed`；`refresh_external_changes` 返回结构（`refreshed` / `conflicts`）不变。
- **验收**：更新 `tests/test_workspace.lua` 中依赖快照的断言；`make check` + `make test` 通过。

### M6a · `comments/` 重定位：extmark 漂移 + 单次 diff 校验

- **依赖**：M1b-C
- **交付**：编辑期间评论锚点跟随后台 buffer 变化而不再每 150ms 重算落盘；重载/发送/恢复时一次校验。
- **范围**：
  - 保留 `basis`（整文件文本快照）作为 diff 基准，但**不再**在 `TextChanged`/`TextChangedI` 时重算或 `batch_update_relocations` 落盘。
  - 实时漂移：每个 worktree 侧评论在其 buffer 上挂一个 extmark（记录 `start_line` / `end_line`），range 从 extmark 读出；extmark 由 `comments/anchors.lua`（或新增 `comments/extmarks.lua`）持有，在评论创建/删除/`dismissed`/`BufWipeout` 时创建与清理；`side == "base"` 与未加载 buffer 不挂 extmark，沿用现有 `base_ref` 逻辑。
  - 校验时机（`BufReadPost` / `FileChangedShellPost` / 发送前 / 会话恢复）：一次 `vim.text.diff(basis, current)` hunk 偏移 + 精确 quote（`sha256`）校验；不匹配即标 `outdated`；**删除**第二阶段"全文唯一 quote 匹配"与 150ms debounce 定时器（`timers_by_buf`）。
  - 跨会话恢复无 extmark，回退到上述 diff 校验。
- **风险与取舍**：大幅重写周围代码但未改引用行时更容易标 `outdated`（原文 snapshot 仍可发送）。
- **验收**：更新 `tests/test_review_relocate.lua` 与 `tests/test_comments.lua` 中依赖两阶段匹配/debounce 的断言；新增"编辑期间不落盘、发送前一次校验"用例；`make check` + `make test` 通过。

### M6b · `comments/` 发送状态机简化

- **依赖**：M6a
- **交付**：评论发送改为"先入队/RPC 成功再改态"，消除乐观落盘 + 4 路径双栈回滚。
- **范围**：`comments/{state,dispatch,protocol}.lua` + `thread/queue.lua`。目标状态机：`draft` →（入队成功）`queued` →（RPC 成功）`sent`；失败/超时/取消 → 统一回到 `draft`（`thread/queue.lua` 仍保留 `queue.system` 不变量）。删除 `in_flight` 维度（`comments/state.lua` 的 `set_in_flight` / `clear_in_flight` / `get_in_flight` / `update_in_flight_status` / `clear_all_in_flight`）与 `rollback_dispatch`；`comments/dispatch.lua` 的 `rollback_marked` / `handle_comment_rollback` / `unsub_rollback` 随之删除；字段校验样板合并到 `comments/protocol.lua` 单点。
- **风险与取舍**：极端中途崩溃时个别已发出评论可能仍停留在 `draft` 态（可重发）。
- **验收**：更新 `tests/test_comments.lua` / `tests/test_comment_dock.lua` / `tests/test_thread.lua` 中依赖 `in_flight` 与回滚路径的断言；`make check` + `make test` 通过。

### M7 · `merge/` 兜底摘要简化

- **依赖**：M1a
- **交付**：Pi 合成失败时的兜底交接内容改为极简摘要。
- **范围**：`merge/collect.lua`（411 行）+ `merge/format.lua`：删除正则引用/工具细节/计划项全量提取与 7 段固定标题（`M.SECTIONS` + `REQUIRED_SECTION_ALIASES` + `has_required_sections`）校验；兜底摘要模板固定为「源 Thread 标题 + 最近 6 条消息 + 未解决评论」（~80L）。`merge/core.lua`：合并冗余的 `normalize_validation` / `validate_target` 透传层。`has_required_sections` 的调用方（`merge/synthesizer.lua` 与相关测试）随模板一并调整。
- **风险与取舍**：Pi 不可用时的兜底交接内容更简略。
- **验收**：更新 `tests/test_merge.lua` 中依赖 7 段校验的断言；`make check` + `make test` 通过。

### M8a / M8b / M8c · 冗余 `pcall` 与内部参数防御清理

- **依赖**：M8a ← M1b-Z、M5、M6b；M8b ← M1b-Z、M2b、M6a、M6b；M8c ← M1b-Z、M2b、M7
- **范围**：M8a = `lua/pide/{util,process,lifecycle,config}.lua` + `workspace/` + `thread/`；M8b = `ui/` + `comments/`；M8c = `review/` + `merge/` + `keys.lua` / `menus.lua` / `health.lua` / `init.lua` / `plugin/pide.lua`
- **删除规则（硬规则，不满足则保留）**：只删除同时满足三条件的 `pcall`——(1) 被包裹的是同仓库纯 Lua 函数（不是 `vim.api.*` / `vim.fn.*` / `uv.*` / `io.*` / `vim.json.*` / 用户回调 / autocmd 回调）；(2) 入参已由同函数内的 `is_valid` / `type(x)` 校验覆盖；(3) 包裹层不跨模块边界（跨模块的防御保留）。同步删除已被前置校验覆盖的内部 `type(x)` / `VALID_*` 重复校验。
- **必须保留**：`thread/transport_pi.lua` 的 `VimLeavePre` `pcall`（未捕获异常会取消后续 handler 与 `VimLeave`）、`lifecycle` 的 autocmd 回调、RPC 回调 `pcall(cb, ...)`、`vim.json.decode`、`uv` / `io` I/O、`util.safe_close_win` / `safe_delete_buf` 的 `pcall`。
- **验收**：每批 PR 附"删除清单 + 保留理由"对照表；`make check` + `make test` 通过；不得跨批修改文件。

### M9b · `health` + 文档 + `windows-latest` 转必需

- **依赖**：M0、M1a、M3a、M3b、M9a
- **交付**：`:checkhealth pide` 显示实际解析到的 Pi 可执行路径与最终命令行；文档声明 Windows 支持；Windows CI 成为必需检查。
- **范围**：`lua/pide/health.lua` 复用 `process.resolve_command`，输出 `display` 字段（能直接暴露 `.cmd` 包装与缺失问题）；`.github/workflows/ci.yml` 去掉 `windows-latest` 的 `continue-on-error`；`README.md`（当前 `Requirements` 写 “macOS or Linux (Windows is not supported)”）、`doc/pide.txt`（当前写 “OS: POSIX systems (macOS / Linux). Windows is not supported.”）、`AGENTS.md`（补 `ui/panel.lua`、`ui/list.lua` 与 L0 原语描述）同 PR 更新。
- **验收**：`windows-latest` job 全绿且为必需；文档与实现一致。

---

## 4. Issue 清单（依赖顺序，阻塞者在前）

Parent epic：#95 `epic(refactor): Windows 支持与公共原语去重（M0–M9b）`；全部 ticket 为其 sub-issue，标签 `refactor` + `ready-for-agent`，阻塞关系为 GitHub 原生 issue dependencies。

| ID | Issue | 标题 | Blocked by |
| --- | --- | --- | --- |
| M0 | #96 | 跨平台测试 runner + `windows-latest` CI（允许红） | — |
| M1a | #97 | L0 跨平台路径原语 + 上层路径收口 + Citation 兼容 | — |
| M3a | #98 | 跨平台进程层（spawn / stop / 判活 / 命令解析） | — |
| M1b-0 | #99 | 事件 / 清理 / helper 原语落地（expand） | #97（M1a） |
| M3b | #100 | 跨平台 PID 锁与进程元数据清理 | #98（M3a） |
| M9a | #101 | 测试套件 Windows 可移植性 | #97（M1a） |
| M1b-A | #102 | 原语迁移：`workspace/` + `thread/` | #99（M1b-0） |
| M1b-B | #103 | 原语迁移：`ui/` | #99（M1b-0） |
| M1b-C | #104 | 原语迁移：`comments/` + `review/` + `merge/` | #99（M1b-0） |
| M7 | #105 | `merge/` 兜底摘要简化 | #97（M1a） |
| M1b-Z | #106 | 原语收尾：删除残留重复实现 | #102、#103、#104（M1b-A/B/C） |
| M2a | #107 | `ui/panel` 公共面板原语 | #103（M1b-B） |
| M5 | #108 | `workspace/buffer_guard.lua` 简化 | #97（M1a）、#102（M1b-A） |
| M6a | #109 | `comments/` 重定位：extmark 漂移 + 单次 diff 校验 | #104（M1b-C） |
| M2b | #110 | `ui/list` 公共列表原语 | #107（M2a） |
| M6b | #111 | `comments/` 发送状态机简化 | #109（M6a） |
| M8a | #112 | 冗余 `pcall` / 参数防御清理：L0 + L1 | #106（M1b-Z）、#108（M5）、#111（M6b） |
| M8b | #113 | 冗余 `pcall` / 参数防御清理：L2（`ui/` + `comments/`） | #106（M1b-Z）、#109（M6a）、#110（M2b）、#111（M6b） |
| M8c | #114 | 冗余 `pcall` / 参数防御清理：L3 + L4 | #106（M1b-Z）、#105（M7）、#110（M2b） |
| M9b | #115 | `health` + 文档 + `windows-latest` 转必需 | #96（M0）、#97（M1a）、#98（M3a）、#100（M3b）、#101（M9a） |

初始可开工（frontier）：**#96 M0、#97 M1a、#98 M3a**。

---

## 5. 规模与净变预估

| 工作包 | 涉及领域 | 预计净变（生产代码） |
| --- | --- | --- |
| M1a · 路径原语 + 上层收口 + citation | `util.lua` + `workspace/` + `thread/` + `ui/` | ~+20L |
| M1b · 事件 / 清理 / helper 原语 | `util.lua` + 全库调用方 | ~-450L |
| M2a + M2b · L2 UI 原语 | `ui/`, `comments/`, `merge/`, `review/` | ~-1,280L |
| M3a + M3b · 跨平台进程 + PID 锁 | `process.lua`, `workspace/{lock,fs}`, `thread/` | ~-250L |
| M5 · `buffer_guard` 简化 | `workspace/buffer_guard.lua` | ~-240L |
| M6a + M6b · `comments` 重定位与状态机 | `comments/{relocate,state,dispatch,protocol,anchors}`, `thread/queue` | ~-770L |
| M7 · `merge` 兜底简化 | `merge/{collect,format,core,synthesizer}` | ~-480L |
| M8a + M8b + M8c · 清理冗余 `pcall` 与内部校验 | 全库收尾 | ~-350L |
| M0 + M9a + M9b · runner / 测试 / `health` / CI / 文档 | `tests/`, `health.lua`, `.github/`, docs | ~+10L |
| **合计（基线 19,724L）** | **生产代码（`lua/` + `plugin/`）** | **~-3,790L (-19.2%) → ~15,934L** |

预估仅用于排期，不作为验收标准。
