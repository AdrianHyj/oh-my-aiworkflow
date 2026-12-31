# oh-my-aiworkflow v2 — PRD 与架构规范

> **状态（截至 2026-12-30）**：
> - 已正式归档 v1（`archive/v1-main`、`archive/v1-task-parallel` 与标签 `v1-final`）并落盘于 `/Users/adrian/Documents/oh-my-aiworkflow` 主分支，完成本机 Rex 控制面激活（15 个 `wf_*` action，0 全局快捷键绑定）及当时版本的自动化回归。当前测试口径见第 6 节。
> - 已连续完成两轮真实生产项目全流程验收并合入 `develop`：
>   1. `Project_My_Daily_News/日报优化`（`T1 || T2 -> T3`，多模型交叉审查拦住线上 6 栏 RSS 兼容 Blocker、`CR-001` 变更闭环、工人超额切换、1,487 项测试通过、推回 `aiw/日报优化` `9adc088`）。
>   2. `Project_My_Daily_News/早报优化`（在同一 `Discuss` 工作区连续开启第二个需求：`T1 || T3 -> T2 -> T4` 共 23 个文件互斥分拆、瞬时网络故障主动唤醒指挥请示并跨模型切换至 `codex_astra`、自动推回 `aiw/早报优化` `e1c3760`、自动向指挥通报完成并已合入 `origin/develop` `99c68e5`）。

---

## 1. 产品目标与核心设计原则

围绕 **Rex 1.0.1（Lua 5.1 + Server API rev 31 + OSC 7501 + OSC 777）** 从零构建一套 7 阶段多模型协作开发工作流：

**需求 → 讨论 → 分拆 → 分发 → 工作 → 检验 → 汇总**

### 四大核心原则
1. **确定性脚本管流程与门禁，LLM 只做结构化判断与创作**：
   - 后台守护进程 `wf_daemon`（纯 Lua 5.1，零 Python 依赖）100% 硬编码驱动状态机、DAG 依赖与 `owns` 冲突计算、`git worktree` 池、确定性测试门禁、补丁采集与安全 rebase 合回；**监工与验收推进绝不依赖 Prompt 让模型自觉敲命令**。
   - LLM 只负责：交互讨论（`discuss`）、只读调研（`research`）、结构化分拆（`plan`）、写代码（`code_simple` / `code_complex`）、全新会话只读审查（`review`）、逐条审查裁决（`triage`）与汇总正文（`summary`）。
2. **默认零干预一气呵成 + 全套分步命令随时可调**：
   - 用户在 `<work> : Discuss` 与指挥确认需求方案后，指挥写出 `01-spec.md` 与 `02-plan.json` 并调用 `wf start`。正常路径自动完成分拆校验、延迟克隆、并发编码、测试与审查、合回、需求分支全量验收和归档 `03-summary.md`。满足交付条件且启用自动推回时，将 `aiw/<work>` 推回本地原仓库并通报。
   - 支持在已完成上一需求的同一个 `Discuss` 窗口直接连续开启下一个新需求（`wf new repo=<路径> work=<新需求> reuse_discuss=true`），自动继承当前指挥模型并无缝替换底部状态看板。
   - 同时保留 `wf` 菜单与 CLI 全套分步子命令（`plan`、`load-plan`、`approve-plan`、`override`、`cr`、`resolve`、`push-back`、`cleanup`、`discard`），随时支持人工分步介入。
3. **按需显隐窗口 + 新任务自动清旧窗 + 实时可读流式动作 + 双端自适应看板**：
   - **主驾驶舱与旧看板自动替换**：每个需求独立 workspace（`<work> · <project>`），主标签页上方为 `<work> : Discuss` 交互式指挥，下方自动挂载 32% 高度无闪烁实时方框**进度看板**（`lua/board.lua`，展示 4 步流水线 `①写码 → ②测试 → ③审查 → ④合回`、活跃 Agent 实时动作、耗时与告警，自适应 186 列桌面宽屏与 42 列 iPhone 窄屏）。**每次新需求或新任务开启（`wf new` / `wf approve-plan` / `wf start`）都会自动关闭同窗口上一个任务的旧状态看板与残留后台块（如已完工需求的 `summary` / 旧任务窗），再新建当前任务的看板**，绝不叠放新旧两个状态框。
   - **开发阶段窗口保留、干完即收、新轮次先清残留**：仅正在运行的写代码模型（`visible_worker_phases = ["code"]`）打开独立标签页，开启实时 `stream-json` 并由 `lua/stream_view.lua` 逐行渲染可读中文动作流（`📖 读取文件`、`✏️ 修改文件`、`💻 执行命令`、`💭 思考`）；该轮写码一结束自动关闭标签页（`auto_close_finished_workers = true`），且每次派发新子任务/重试新一轮或退出 `Escalate` 时都会自动清扫残留旧任务窗；`review` / `triage` / `summary` 全程走 `detached` 隐藏后台块。
4. **原仓库零污染 + 延迟克隆 + 磁盘单一真相源**：
   - 讨论阶段直接在**原项目目录**只读展开（免新建 `.git` 触发 Claude 信任弹窗、不往原仓写任何临时文件），`01-spec.md` 暂存于 `~/.aiworkflow/<project>/<work>/`；直到 `wf start` / `approve-plan` 才本地 clone 到 `~/aiw/<project>/<work>/`（分支 `aiw/<work>`，取消 upstream 跟踪防误推）。非 git / 空目录自动进入纯讨论模式（`is_git = false`）。
   - 所有状态原子落盘于 `state.json`（带 `.state.wlock` 目录互斥锁与 `control_seq` 控制面序列号合并），长耗时测试期间绝不冲掉人工控制操作。

---

## 2. 7 阶段流程与契约总表

| 阶段 | 执行方 | 核心产物 | 关键规则与门禁 |
| --- | --- | --- | --- |
| **1. 需求** | `wf` → `New Requirement…`（或同窗 `wf new ... reuse_discuss=true`） | `state.json` + 初始 `01-spec.md` + 底部实时看板 | 2 步创建：选目录（置顶当前 `pwd` 需回车确认 / 空工作区 / 扫描 `~/Documents` git 仓库 / 手输新建）→ 填中英文需求名 `<work>`；自动创建 `<work> · <project>` workspace、`<work> : Discuss` 与底部进度看板（若复用当前 `Discuss` 则自动关掉上一任务旧看板与残留块并继承当前指挥模型） |
| **2. 讨论** | 指挥交互 TUI（默认 `claude_opus`）+ 可选 `research` | 冻结版 `01-spec.md` | 原目录只读讨论，覆盖目标、范围/非目标、方案取舍、边界错误处理、可测试验收标准、锁文件风险与 `setup_cmd`/`test_cmd` |
| **3. 分拆** | 指挥直接生成或 `wf plan` + **`wf start`** | `02-plan.json` | 按 `schemas/plan.schema.json` 校验计划、无环 DAG 和锁文件独立任务。分拆前预扫 `tests/`，把关联测试纳入 `owns`。显式指定的 `approved_tasks` 支持任务 ID 数组或逗号分隔的字符串，须非空、ID 已知且包含所选任务的全部依赖，克隆前完成校验。 |
| **4. 分发** | `wf_daemon` (`dag.ready_tasks`) | `~/aiw/<project>/<work>.worktrees/1..N/` + `tasks/<T*>/task.md` | 并发上限 `max_parallel_tasks = 3`；同时满足依赖已完成、`owns` 互不重叠、无在跑锁文件任务才派发；每个槽位独立 `git worktree`（分支 `aiw/<work>-T1`），完工复用槽位；派发前自动清扫非在跑残留子任务窗 |
| **5. 工作** | `code_simple`（默认 Codex） / `code_complex`（默认 AGY） | 工作区代码与测试改动 + `result-<N>.md` | 严禁工人执行 `git commit`/`push`；开发标签页实时流式展示读写与测试动作，跑完即自动关闭；返工/超额切换轮次原地保留脏 worktree 与未提交改动 |
| **6. 检验** | 编排器确定性测试 → 独立 `review` → 指挥 `triage` | `diff-<N>.patch`、`test-<N>.log`、`review-<N>.json`、`triage-<N>.json` | 编排器检查冲突标记和 `scope_drift`，运行 `accept_cmd`，通过后重新采集候选树送审。有 finding 时逐条裁决 `fix`、`reject` 或 `needs_spec_change`，编排器按条目重算结论。提交前校验候选树与送审一致。需求分支未动时快进，需 rebase 时在 worktree 合并重测通过后才推进需求分支。 |
| **7. 汇总与交付** | 编排器全量验收 → 指挥 `summary` → 推回本地原仓库 | `acceptance-test.log`（运行测试时）、`03-summary.md`、原仓库本地分支 `aiw/<work>` | 按下述交付条件校验，通过后按配置自动推回或等待手动推回。完成后标记 `done`，通过现有 `Discuss` 与 OSC 777 通知机制通报。 |

### 交付条件

守护进程、`wf push-back` 与 **Accept & Push Branch Back…** 菜单使用同一套交付检查。Git 需求须已克隆并进入交付阶段，同时满足以下条件。

1. 没有在跑的调用、人工接管或正在进行的推回，派发未冻结，指挥未暂停。
2. 每项任务都已完成或跳过，至少完成一项。存在跳过项时须接受本次部分交付。
3. 在固定的需求分支提交上执行项目 `project.toml` 中的全量 `test_cmd`，通过或由用户接受允许豁免的失败。`state.json` 的 `acceptance` 保存命令、退出码、超时标记、分支 SHA、日志路径和时间。未配置 `test_cmd` 时记录验收基线，在 `warnings` 和汇总中注明「未配置全量测试」，继续交付。
4. 缓存目录和目标提交均有有效的 `03-summary.md`，或用户已接受缺少有效汇总。汇总生成、写入或提交失败会自动重试一次。没有可提交的内容视作归档成功。
5. 验收后的需求分支历史仍以验收提交为基线，新增提交的改动限于 `docs_dir`。验收后出现范围外改动或分支历史偏离基线时，进入 `delivery_blocked`，可用 `retry` 重新验收，或用 `abort` 终止。

| 闸门 | 触发条件 | 动作 |
| --- | --- | --- |
| `partial_delivery` | 已完成至少一项且有跳过项 | `retry` 恢复跳过的任务，`accept` 接受部分交付并继续验收，`abort` 终止 |
| `nothing_delivered` | 任务均已结束，完成数为 0 | `retry` 恢复跳过的任务，`abort` 终止 |
| `acceptance_failed` | 全量测试失败或超时，或项目配置无法加载、解析或校验 | `retry` 重跑验收，有有效验收基线时可用 `accept` 接受现状并继续，`abort` 终止。验收前的分支或工作树校验失败时仅提供 `retry` 和 `abort`。 |
| `summary_failed` | 生成或归档汇总经自动重试后仍失败，或交付检查发现汇总无效 | `retry` 重跑汇总，`accept` 接受缺少有效汇总并继续，`abort` 终止 |

通过 `wf resolve run_dir="<运行目录>" action=accept` 接受当前闸门的例外。`delivery_acceptances` 保存确认记录，有可归档的汇总时写入汇总。等待中的闸门写入状态，沿用现有机制通知 `Discuss`。看板分别统计完成与跳过。

`auto_push_back_on_complete` 控制自动推回，`auto_close_finished_workers` 控制自动关工人窗，两者默认开启，各自独立于 `auto_prompt_on_complete` 的提示设置。旧配置中的 `force_auto_push_back` 可继续读取。手动 `wf push-back` 在交付条件不满足时列出原因并拒绝，菜单只列可推回的需求。已完成且已推回时重复执行返回成功。

---

## 3. 代码模块结构（`/Users/adrian/Documents/oh-my-aiworkflow`）

- `config/models.toml`：模型 Profile 表、角色默认路由与备用链、并发/预算/窗口显隐/自动降级/自动推回策略、三家额度匹配词。
- `bin/wf`（软链至 `~/.local/bin/wf`）与 `bin/wf-wrap`（POSIX 执行包装器：OSC 7501 状态、原始 NDJSON `tee` 落盘 + `--pretty` 实时可读流管道、递归进程树超时强杀、原子 `meta.json`）。
- `lua/` 核心引擎（纯 Lua 5.1）：
  - `util.lua`：UTF-8 安全中文 `slugify`、原子文件读写、JSON 提取、报错签名归一化。
  - `config.lua`：纯 Lua TOML 解析器与项目级 `~/.aiworkflow/<project>/project.toml` 加载。
  - `rex_compat.lua`：Rex 1.0.1（API rev 31）兼容层（自动 `ensure_attached`、窗格/分屏/`detached` 后台块/`detach_block`/`reveal_block`、跨客户端聚焦）。
  - `state.lua`：`state.json` 单一真相源（`.state.wlock` 目录锁 + `control_seq` 并发合并 + `schema_version == 2` 过滤）。
  - `dag.lua`：计划契约校验、3 色 DFS 环检测、`owns` 重叠与锁文件串行调度、CR 四类影响分析。
  - `git.lua`：只读 `preflight`、延迟本地 `clone`（自动继承或回溯原仓提交者身份）、`worktree` 复用、含未跟踪文件的 `diff.patch`、越界与冲突标记扫描、FF / Rebase+重测安全合并、本地 `push-back`。
  - `agent.lua`：Claude Code / Codex / AGY 参数构建（无头 `stream-json` 与交互 TUI 恢复）、额度预检与匹配、单 JSON / 多行 NDJSON 统一解析。
  - `verify.lua`：确定性 shell 测试执行、`review`/`triage` 结构化校验与裁决重算、连续重复报错熔断（`thrashing`）。
  - `delivery.lua`：统一检查交付状态、验收基线、汇总和用户确认记录。
  - `handoff.lua`：指挥全套移交打包（抓取旧 `Discuss` 对话记录 + 文档 + 在途任务）、ACK 握手确认与崩溃回滚、指挥超额恢复报告、**编排器→交互式指挥送达闭环确认（6s 吞回车自动补发重试 + `wf_gate_alert` 跨端弹窗兜底）**。
  - `board.lua`：底部无闪烁方框实时进度看板（活跃 Agent 动作、4 步进度、桌面宽屏/iPhone 42 列窄屏自适应、**同窗旧任务看板与残留后台块自动替换清理**、OSC 777 系统通知、6s 反向守护自愈 `wf_daemon`）。
  - `stream_view.lua`：三家 CLI `stream-json` / `--json` 实时可读动作流渲染器与最新动作提取器。
  - `daemon.lua`：非阻塞事件驱动守护进程（`rex.on` + `rex.every`、孤儿中间态恢复、子任务启动前残留窗口清扫、零静默死锁看门狗）。
  - `main.lua`：CLI 全子命令入口（`new`［含 `reuse_discuss=true` 原地连续开需求］、`list`、`status`、`board`、`plan`、`load-plan`、`approve-plan`、`start`、`ready`、`override`、`wait-handover`、`cr`、`resolve`、`push-back`、`cleanup`、`discard`、`reconcile`、`daemon`、`stream-view`、`models`）。
- `rex/init.lua`：Rex 服务端控制面（15 个 `wf_*` action，跨设备 `rex.ui.pick` / `rex.ui.input`）。
- `roles/{discuss,research,plan,code,review,triage,summary}.md` & `schemas/{plan,review,triage}.schema.json`。
- `tests/run_tests.lua`、`tests/lib/harness.lua` 和 `tests/unit/*.lua` 提供离线回归。`tests/run_e2e.lua` 和 `tests/run_gates_e2e.lua` 提供真实 Rex 端到端测试。

---

## 4. 模型配置与关键保障机制

### 默认 Profile 与职责分配
- **Profiles**：`claude_opus`（`claude-opus-5-6`, `xhigh`）、`agy_carbon`（`gemini-4-carbon-high`, 讨论首选备用）、`claude_sonnet`（`sonnet`）、`agy_neon`（`gemini-4-neon-high`）、`codex_sol`（`gpt-6.2-sol`, `xhigh`）、`codex_astra`（`gpt-6.3-astra`, `high`）。
- **指挥职责组（`conductor`）**：`discuss` + `plan` + `triage` + `summary` 统一联动（默认 `claude_opus`，备用链 `agy_carbon → codex_astra → agy_neon`）。
- **工人与审查**：`research = claude_sonnet`；`code_complex = agy_neon`；`code_simple = codex_sol`；`review = codex_astra`（强制全新隔离只读会话）。

### 五大关键可靠性机制
1. **统一指挥切换（ACK 握手 + 失败回滚）**：切 `conductor` 同步切四项指挥职责、抢占旧指挥在途无头调用、在跑工人结果无缝归新指挥；旧 `Discuss` 改标 `(待交接确认)` 保留，**必须等新指挥读完 `conductor-handoff.md` 写出 `handoff/ack-*.ok` 后才自动关闭旧窗**（异常退出自动回滚）。
2. **双轨额度超限处理**：
   - **工人/审查超额**：默认自动按 `fallback` 链零轮次惩罚切换备用模型续跑（原地保留 worktree）；整条备用链耗尽才暂停请示。
   - **指挥超额**：严守交接安全锁（`auto_fallback_conductor_quota = false`），进入 `conductor_paused = true` 冻结新派发、让在跑健康工人做完测试与审查排入 `awaiting_conductor`、**硬锁指挥切换**；额度恢复后一键生成 `recovery-report.md` 排空队列。
3. **五层「零沉默主动找人」保障**：
   - ① 崩溃遗留孤儿中间态（`verifying`/`merging`/`working`）重启自动续接；
   - ② 任何无在跑任务且未完成的静默停滞（如跳过前置任务引发 `blocked_dependency`）一律强制转为显式 `waiting_human` 闸门；
   - ③ 向 `Discuss` 推送短唤醒指令（全文落盘 `handoff/latest-gate.md`，规避 macOS PTY 1024 字节行缓冲限制），用 OSC 7501 / 终端输出校验指挥真正醒来，吞回车时 6s 自动补发回车（最多 3 次）；
   - ④ 若指挥自身超额暂停、`Discuss` 已关闭或 3 次唤醒未响应，自动在所有已连客户端（Mac + iPhone）弹出 `wf_gate_alert` 操作面板 + OSC 777 系统横幅通知；
   - ⑤ 底部看板 `board.watch` 每 6s 巡检 `wf_daemon` 存活并在异常退出时自动拉起。
4. **需求变更（CR）与返工停滞熔断**：`Submit Change Request (CR)…` 冻结新派发并生成 `CR-NNN.md` 与 DAG 影响分类。`unfreeze` 支持热同步更新后的 `01-spec.md` 和 `02-plan.json`，保留已完成任务和在途 worktree。默认 `max_rounds = 3` 指每个任务共 3 次自动写码机会，即首次实现加最多 2 次返工。默认连续 2 轮归一化报错签名相同即提前熔断。
5. **安全清理、窗口零残留与一键放弃**：`Cleanup Completed Run…` 强制校验 `done`/`aborted`、无存活 daemon 且需求分支已存在于原仓库（清理 `mode=all` 时同步关闭该已完成任务的残留看板与后台块）；`Abort & Discard Run…`（首项 `Cancel` 防误触）一键停 daemon、关看板与工人窗、删 `~/aiw` 与 `~/.aiworkflow` 对应目录并销毁专属 Rex workspace。

### 运行预算

`max_total_invocations` 默认 40 次，`max_run_seconds` 默认 14,400 秒，各设为 `0` 表示该项不限。时间只按模型调用和测试的实际运行计入 `state.json` 的 `busy_seconds`，并行时重叠区间只计一次。讨论、等待人工输入、守护进程停止以及单独运行 `setup_cmd` 的时间排除在外。

任一额度用完后派发停在 `budget` 闸门，提供 `extend_budget` 和 `abort`。`wf resolve run_dir="<运行目录>" action=extend_budget` 为有上限的次数和时间各追加一份原额度，继续被拦下的步骤，保留当前任务轮次。

---

## 5. `wf` 菜单与命名规范

在任意 Rex 终端输入 `wf`：
1. `New Requirement…`
2. `Open Progress Board…`
3. `Show Runs Status…`
4. `Approve Plan & Dispatch…`
5. `Override Model for Role…`
6. `Resolve Waiting Gate…`
7. `Submit Change Request (CR)…`
8. `Resume Orchestrator Daemon…`
9. `Accept & Push Branch Back…`
10. `Cleanup Completed Run…`
11. `Abort & Discard Run…`

标题统一命名：
- Workspace / Session：`<work> · <project>`
- 主驾驶舱标签页：`<work> : Discuss`（上方 `discuss` + 下方 `<current_work> : board` 分屏，同窗连续开新需求时自动关旧看板换新看板）
- 开发阶段实时流式标签页：`<work> : <T1>:code_complex` / `<work> : <T2>:code_simple`（仅写码期间可见，跑完或重派新一轮时自动关闭旧窗）
- 人工接管标签页：`<work> : <T1>:Escalate`（退出后自动关闭并续跑测试与审查）

## 6. 回归测试与批次边界

从待测仓库或 worktree 根目录运行离线入口。全量运行包含 **117 项**，自动加载 `tests/unit/*.lua`，并通过 `loadfile` 检查 `lua/`、`rex/` 和 `tests/` 下的 Lua 文件。测试使用临时目录、假程序和桩函数隔离真实的 Rex 会话、模型与网络。

```sh
rex do "$PWD/tests/run_tests.lua"
```

端到端测试使用假模型和临时配置，在真实 Rex 服务上创建测试会话和窗格。`tests/run_e2e.lua` 覆盖 1 项基础全链路，`tests/run_gates_e2e.lua` 覆盖 15 项闸门和工作流场景。两个入口默认在产生副作用前拒绝运行，仅在专用的独立 Rex 服务上按需启用。

```sh
WF_ALLOW_LIVE_REX=1 rex do "$PWD/tests/run_e2e.lua"
WF_ALLOW_LIVE_REX=1 rex do "$PWD/tests/run_gates_e2e.lua"
```

### 批次边界

第 1 批改动覆盖测试隔离、送审与提交一致性、结果校验、失败识别与运行预算，以及交付把关。其余 64 条发现留待第 2–5 批，涉及状态锁与并发、清理与目录归属、暂停与重试、额度与移交、看板显示。手动和自动换模型的轮次计数归第 4 批。第 1 批对两个端到端入口仅做语法检查。
