# oh-my-aiworkflow v2 — PRD 与架构规范

> **状态（截至 2026-12-31）**：
> - 已正式归档 v1（`archive/v1-main`、`archive/v1-task-parallel` 与标签 `v1-final`）并部署激活于 `/Users/adrian/Documents/oh-my-aiworkflow` 主分支（16 个 `wf_*` action，0 全局快捷键绑定），通过 **125 项离线回归测试**（全量隔离支架与零会话泄漏守卫、候选树一致性、审查裁决契约、独立总审超轮次防扩散仲裁与总审锁定核销模式、失败识别与 0-token 网络瞬断阶梯退避、运行预算、交付把关、角色契约护栏及全仓语法校验；专用 Rex 服务另备 1 + 16 项端到端测试，详见第 6 节）；后续演进统一遵循新分支 + GitHub PR 审核合入规范。
> - 已在真实生产项目 `Project_My_Daily_News` 连续跑通 `日报优化`、`早报优化`、`早报容量调优`、`午报问题` 四轮完整需求交付。

---

## 1. 产品目标与核心设计原则

围绕 **Rex 1.0.1（Lua 5.1 + Server API rev 31 + OSC 7501 + OSC 777）** 从零构建一套 8 阶段多模型协作开发工作流：

**需求 → 讨论 → 分拆 → 方案与难度评审 → 分发 → 工作 → 检验 → 汇总**

### 四大核心原则
1. **确定性脚本管流程与门禁，LLM 只做结构化判断与创作**：
   - 后台守护进程 `wf_daemon`（纯 Lua 5.1，零 Python 依赖）100% 硬编码驱动状态机、开工前方案评审门禁（`require_plan_review = true`）、DAG 依赖与 `owns` 冲突计算、`git worktree` 池、确定性测试门禁、候选树补丁采集与安全 rebase 合回及交付把关；**监工与验收推进绝不依赖 Prompt 让模型自觉敲命令**。
   - LLM 只负责：交互讨论（`discuss`）、只读调研（`research`）、结构化分拆（`plan`）、**全新零记忆开工前方案与难度评审（`plan_review`）**、写代码（`code_simple` / `code_complex`）、全新零记忆代码审查（`review`）、逐条审查裁决（`triage`）与汇总正文（`summary`）。
2. **两步拍板开工（独立零记忆方案评审）+ 开工后全自动推进 + 超额严禁私自降级**：
   - **第一步（方案拆解与零记忆独立评审）**：用户在 `<work> : Discuss` 与指挥（默认 **`agy_carbon`**，第一备选 **`claude_opus`**）讨论、研读并确认技术方案与拆解草案后，先调用 `wf review-plan` 启动**全新零记忆独立评审角色 `plan_review`**（默认 **`claude_fable` `xhigh`**，第一备选 **`claude_opus` `xhigh`**；即使与指挥同模型也强制 `--no-session-persistence` 零记忆冷启动），结合原仓库代码核查方案完整性、任务拆解/`owns` 边界以及决定写码模型路由的 `complexity` 困难度评级，产出 `02-plan-review.md` 与 `02-plan-review.json`。
   - **第二步（用户结合评审拍板正式开工）**：指挥将「拆解方案 + 独立评审意见」呈现给用户，**由用户最终决定是否同意开工**后再调 `wf start`（未经 `plan_review` 直接调 `wf start` 会被脚本硬拦截）；开工后正常路径从**延迟克隆 → 并发编码 → 测试与候选树审查/裁决/返工 → rebase 合回 → 需求分支全量验收 → 归档 `03-summary.md` → 满足交付条件时推回本地原仓库分支 `aiw/<work>` → 主动向用户通报**全程自动推进，同时保留全套分步 CLI 与菜单子命令随时支持人工介入。
   - **全角色超额严禁私自降级（思考强度不可擅降）**：`auto_fallback_on_quota = false`、`auto_fallback_conductor_quota = false`。任何角色（`plan_review`、`code_*`、`review`、`research`、`conductor`）额度不足时绝不静默切换低配模型或调低 `xhigh`/`high` 思考强度，第一时间原地卡停通知指挥再向用户请示（指挥自身超额则直接通知用户）。
3. **动态高度看板 + `PR` 评审与任务全透明可视化 + 新任务自动清旧窗**：
   - **主驾驶舱与动态高度分屏**：每个需求独立 workspace（`<work> · <project>`），主标签页上方为 `<work> : Discuss`，下方常驻无闪烁实时方框**进度看板**（`lua/board.lua`）。看板通过 `session.resize_pane` **按实际渲染行数动态伸缩分屏高度**（纯讨论期仅占 ~8 行 / ~16%，`wf review-plan` 或正式任务启动后自动撑开完整展示 `PR` 方案评审专行 + `T1..Tn` 4 步流水线 + 活跃 Agent 实时动作流及思考强度，上限不超过 42% 且不抢夺用户手动鼠标拖拽），自适应 186 列桌面宽屏与 42 列 iPhone 窄屏。
   - **新旧任务零残留与已关工作区一键恢复**：每次开启新需求或新轮次自动关闭同窗旧看板与残留任务块（同窗 `wf new ... reuse_discuss=true` 自动继承当前指挥模型并归档前序纯讨论壳）；选单默认仅展示进行中需求且以 `<work> · <project>`（`<work>` 大头）命名；若未完成需求的工作区曾被关闭，任意 `wf` 入口（`Show Runs Status…` / `Open Progress Board…` / `wf reopen`）均会自动重建工作区恢复磁盘现场。
   - **开发阶段窗口保留、干完即收**：仅在跑写码模型（`visible_worker_phases = ["code"]`）打开独立标签页实时渲染 `📖 读取` / `✏️ 修改` / `💻 命令` / `💭 思考` 中文可读动作流，跑完立即按 `auto_close_finished_workers` 自动关闭；`plan_review` / `review` / `triage` / `summary` 全程 `detached` 后台运行并在进度看板实时汇报。
4. **原仓库零污染 + 延迟克隆 + 磁盘单一真相源**：
   - 讨论与 `plan_review` 阶段均在**原项目目录**只读展开，产物暂存于 `~/.aiworkflow/<project>/<work>/`；直到用户看过评审同意开工（`wf start` / `approve-plan`）才本地 clone 到 `~/aiw/<project>/<work>/`（分支 `aiw/<work>`，取消 upstream 跟踪防误推）。非 git / 空目录自动进入纯讨论模式（`is_git = false`）。
   - 所有状态原子落盘于 `state.json`（带 `.state.wlock` 目录互斥锁与 `control_seq` 控制面序列号合并）。

---

## 2. 8 阶段流程与契约总表

| 阶段 | 执行方 | 核心产物 | 关键规则与门禁 |
| --- | --- | --- | --- |
| **1. 需求** | `wf` → `New Requirement…`（或同窗 `wf new ... reuse_discuss=true`） | `state.json` + 初始 `01-spec.md` + 底部紧凑动态高度看板 | 2 步创建：选目录 → 填中英文需求名 `<work>`；自动创建 `<work> · <project>` workspace、`<work> : Discuss` 与按行数动态分配高度的底部看板（复用当前 `Discuss` 时自动关旧看板与残留块并继承指挥模型） |
| **2. 讨论** | 指挥交互 TUI（默认 `agy_carbon`，备选 `claude_opus`）+ 可选 `research` | 冻结版 `01-spec.md` | 原目录只读讨论，覆盖目标、范围/非目标、方案取舍、边界错误处理、可测试验收标准、锁文件风险与 `setup_cmd`/`test_cmd` |
| **3. 分拆** | 指挥直接生成或 `wf plan` | `02-plan.json` | 强制遵守 `schemas/plan.schema.json`（所有子任务 `profile` 默认必须为 `null`，严禁跨需求延续临时覆盖或用脚本直改 `state.json`）；分拆前预扫 `tests/` 关联测试纳入 `owns`；缺陷修复任务必须在 `test_points` 包含“先红后绿”复现用例；硬校验无环 DAG 与锁文件独立任务；显式指定的 `approved_tasks` 支持任务 ID 数组或逗号分隔字符串，须非空、ID 已知且依赖闭合，克隆前完成校验 |
| **3.5 方案与难度评审** | 全新零记忆 `plan_review`（默认 `claude_fable` `xhigh`，备选 `claude_opus` `xhigh`） | `02-plan-review.json` + `02-plan-review.md` | 通过 `wf review-plan` 启动**零记忆独立会话**，看板同步展开 `PR` 专行实时展示评审动作与跳秒；逐任务核验 `complexity` 评级（决定派给哪个写码模型）、拆解边界与缺陷修复任务的“先红后绿”复现门禁，存在 `blocker`/`major`、难度错配或复现门禁缺失时强制标 `revise`；审完进入 `plan_approval` 等用户最终拍板（未评审直接调 `wf start` 会被硬拦截；超额不降级，直接卡停通知指挥汇报用户） |
| **4. 分发** | 用户同意开工后 `wf start` → `wf_daemon` (`dag.ready_tasks`) | `~/aiw/<project>/<work>.worktrees/1..N/` + `tasks/<T*>/task.md` | 重新同步最新 `02-plan.json`，本地 clone 并归档 `01-spec.md` / `02-plan.json` / `02-plan-review.md`；并发上限 `max_parallel_tasks = 3`；同时满足依赖已完成、`owns` 互不重叠、无在跑锁文件任务才派发 |
| **5. 工作** | `code_simple`（默认 `codex_sol` `xhigh`） / `code_complex`（默认 `agy_neon`） | 工作区代码与测试改动 + `result-<N>.md` | 严禁工人执行 `git commit`/`push`；强制执行 Deslop 三条红线（禁 Mock 掉被测主体的假单测、禁静默吞异常与硬编码特判、禁流水账废话注释与僵尸代码）、缺陷修复“先红后绿”复现验证及 `result-<N>.md` 物理行为实证（Prove It Works）；开发标签页实时流式展示读写与测试动作，跑完即自动关闭；返工/暂停恢复/超额卡停原地保留校验过的脏 worktree 与未提交改动 |
| **6. 检验** | ① 编排器确定性测试 → ② 零记忆 `review` → ③ 指挥 `triage`（或第 3 次未过时委派**独立总审 `review_arbiter`**） | `diff-<N>.patch`、`test-<N>.log`、`review-<N>.json`、`triage-<N>.json` / `arbiter-<N>.md` | ① 脚本检查冲突标记和 `scope_drift`，运行 `accept_cmd`，通过后重新采集候选树送审；② 全新零记忆只读会话审查（含 untracked 新文件、外部行为契约覆盖度与 Deslop 三条红线核验）；③ 前 2 轮有 finding 时由指挥 `triage` 裁决，**第 3 次审查仍未收敛时直接委派零记忆独立总审（`review_arbiter`）审判审查内容是否范围扩散**：全属扩散则当场 `pass` 合回，确有真缺陷则封存扩散黑名单并将第 4 轮返工与复审切换为遵循 `@poteto` 工程护栏的**总审锁定核销模式（Locked-Checklist Mode）**（支持总审动态接管闭环复审）；提交前校验候选树一致，需求分支动过则先 rebase 并合并重测全绿才推进 |
| **7. 汇总与交付** | 编排器全量验收 → 指挥 `summary` → 推回本地原仓库 | `acceptance-test.log`（运行测试时）、`03-summary.md`、原仓库本地分支 `aiw/<work>` | 按下述交付条件校验；汇总报告除任务矩阵外提炼物理行为实证、核心不变式影响确认及（返工或抓出共性隐患时的）Review-to-Lint ≤10 行防回归棘轮建议；通过后按配置自动推回或等待手动推回，完成后标记 `done`，通过现有 `Discuss` 与 OSC 777 通知机制通报。 |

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

- `config/models.toml`：模型 Profile 表、9 角色默认路由与备选表、并发/预算/窗口显隐/严禁超额自动降级/开工前强制评审/自动推回策略、三家额度匹配词。
- `bin/wf`（软链至 `~/.local/bin/wf`）与 `bin/wf-wrap`（POSIX 执行包装器：OSC 7501 状态、原始 NDJSON `tee` 落盘 + `--pretty` 实时可读流管道、递归进程树超时强杀、原子 `meta.json`）。
- `install.sh`：幂等安装与迁移脚本（更新 `~/.config/rex/init.lua` 加载路径、`~/.local/bin/wf` 软链并清理废弃旧软链）。
- `lua/` 核心引擎（纯 Lua 5.1）：
  - `util.lua`：UTF-8 安全中文 `slugify`、原子文件读写、JSON 提取、报错签名归一化。
  - `config.lua`：纯 Lua TOML 解析器与项目级 `~/.aiworkflow/<project>/project.toml` 加载。
  - `rex_compat.lua`：Rex 1.0.1（API rev 31）兼容层（自动 `ensure_attached`、窗格/分屏/`resize_pane`/`detached` 后台块/`detach_block`/`reveal_block`、跨客户端聚焦）。
  - `state.lua`：`state.json` 单一真相源（`.state.wlock` 目录锁 + `control_seq` 并发合并 + `active_only` 过滤已完成及被接替的纯讨论壳）。
  - `dag.lua`：计划契约校验、3 色 DFS 环检测、`owns` 重叠与锁文件串行调度、CR 四类影响分析。
  - `git.lua`：只读 `preflight`、延迟本地 `clone`（自动继承或回溯原仓提交者身份）、`worktree` 复用与分支校验、临时索引候选树与含未跟踪文件的 `diff.patch`、越界与冲突标记扫描、FF / Rebase+重测安全合并、固定 SHA 本地 `push-back`。
  - `agent.lua`：Claude Code / Codex / AGY 参数构建（无头 `stream-json`、`fresh_session` 零记忆 `--no-session-persistence` 硬隔离、严格不降级模型解析与交互 TUI 恢复）、额度预检与匹配、单 JSON / 多行 NDJSON 及流式成功终态严格校验。
  - `verify.lua`：确定性 shell 测试执行、`plan_review` / `review` / `triage` 结构化强校验与结论重算、`02-plan-review.md` 报告渲染、连续重复报错熔断（`thrashing`）。
  - `delivery.lua`：统一检查交付状态、验收基线、汇总和用户确认记录。
  - `handoff.lua`：指挥全套移交打包（抓取旧 `Discuss` 对话记录 + 文档 + 在途任务）、ACK 握手确认与崩溃回滚、指挥超额恢复报告、编排器→交互式指挥送达闭环确认（6s 吞回车自动补发重试 + `wf_gate_alert` 跨端弹窗兜底）。
  - `board.lua`：底部无闪烁方框实时进度看板（按内容行数动态 `resize_pane` 调整分屏高度、`PR` 方案评审专行 + 子任务 4 步流水线、活跃 Agent 动作与思考强度展示、桌面宽屏/iPhone 42 列窄屏自适应、同窗旧看板与残留后台块自动清理、OSC 777 系统通知、6s 反向守护自愈 `wf_daemon`）。
  - `stream_view.lua`：三家 CLI `stream-json` / `--json` 实时可读动作流渲染器与最新动作提取器。
  - `daemon.lua`：非阻塞事件驱动守护进程（`rex.on` + `rex.every`、孤儿中间态恢复、子任务启动前残留窗口清扫、超额原地卡停上报、活跃时间预算统计、交付把关与零静默死锁看门狗）。
  - `main.lua`：CLI 全子命令入口（`new`［含 `reuse_discuss=true`］、`list`、`status`、`reopen`、`board`、`plan`、`load-plan`、`review-plan`、`approve-plan`、`start`、`ready`、`override`、`wait-handover`、`cr`、`resolve`［含 `pause` 人工冻结、`extend_budget`、`accept` 与阶段感知 `fallback`/`retry`］、`push-back`、`cleanup`、`discard`、`reconcile`、`daemon`、`stream-view`、`models`）。
- `rex/init.lua`：Rex 服务端控制面（16 个 `wf_*` action，`<work> · <project>` 选单标题，跨设备 `rex.ui.pick` / `rex.ui.input`）。
- `roles/{discuss,research,plan,plan_review,code,review,triage,summary}.md` & `schemas/{plan,plan_review,review,triage}.schema.json`。
- `tests/run_tests.lua`、`tests/lib/harness.lua`、`tests/unit/*.lua` 与 `tests/fake_agent.sh` 提供离线回归；`tests/run_e2e.lua` 和 `tests/run_gates_e2e.lua` 提供真实 Rex 端到端测试。

---

## 4. 模型配置与关键保障机制

### 默认 Profile 与职责分配
- **Profiles**：`agy_carbon`（`gemini-4-carbon-high`）、`claude_fable`（`claude-fable-5-2`, `xhigh`）、`claude_opus`（`claude-opus-5-6`, `xhigh`）、`claude_sonnet`（`sonnet`）、`agy_neon`（`gemini-4-neon-high`）、`codex_sol`（`gpt-6.2-sol`, `xhigh`）、`codex_astra`（`gpt-6.3-astra`, `high`）。
- **指挥职责组（`conductor`）**：`discuss` + `plan` + `triage` + `summary` 统一联动（**默认 `agy_carbon`，第一备选 `claude_opus`**，后续 `codex_astra → agy_neon`）。
- **独立总审职责组（`arbiter`：双任务统一联动）**：**默认 `claude_fable`（`xhigh`），第一备选 `claude_opus`（`xhigh`）**；强制 `fresh_session = true` 全新零记忆只读会话：
  1. **任务 ① 开工前方案与难度评审（`plan_review`）**：核查方案完整性、`owns` 拆解边界及决定写码模型路由的 `complexity` 评级；
  2. **任务 ② 超轮次审查防扩散仲裁与收敛方案重定（`review_arbiter`）**：当子任务第 3 次审查仍未通过时自动介入，剥离封存范围扩散项，若无真缺陷直接放行合回，若有真缺陷则启动唯一 1 轮遵循 `@poteto` 工程护栏（测外部真实行为、先红后绿复现、Deslop 零吞错/零假单测/零特判、窄增量文件边界与 `Prove It Works` 物理实证）的**总审锁定核销模式（Locked-Checklist Mode）**，并动态决定由原审查模型按锁定清单复审（`locked_checklist`）或由独立总审模型直接接管闭环复审（`arbiter_takeover`）。
- **调研、工人与代码审查**：`research = claude_sonnet`；`code_complex = agy_neon`；`code_simple = codex_sol`（`xhigh`）；`review = codex_astra`（`high`，同样强制 `fresh_session = true` 全新零记忆只读会话）。

### 五大关键可靠性机制
1. **统一指挥切换（ACK 握手 + 失败回滚）与普通暂停分离**：切 `conductor` 同步切四项指挥职责、抢占旧指挥在途无头调用、在跑工人结果无缝归新指挥；旧 `Discuss` 改标 `(待交接确认)` 保留至新指挥写出 `handoff/ack-*.ok` 后才自动关闭（异常退出自动回滚）。人工暂停（`action=pause`）只冻结派发而不锁死指挥切换，与真正的指挥超额锁（`pause_conductor`）严格分离。
2. **全角色超额即卡停汇报（严禁私自降级模型或思考强度）**：
   - **方案评审 / 写码工人 / 代码审查 / 调研超额**（`auto_fallback_on_quota = false`）：绝不静默降级或调低 `xhigh`/`high` 思考强度！第一时间原地保留工作现场、进入 `waiting_kind = "quota"` 卡停并记录 `waiting_phase` / `waiting_role`，自动唤醒 `Discuss` 指挥向用户通报卡停原因与备选方案，等用户明确拍板后才按对应阶段原地切换或重试。
   - **指挥超额**（`auto_fallback_conductor_quota = false`）：进入 `conductor_paused = true` 冻结新派发、让在跑健康工人做完排入 `awaiting_conductor`、默认锁住切换（UI 提供显式二次确认强制磁盘移交兜底），并通过跨端 `wf_gate_alert` + OSC 777 系统横幅直接通知用户（交互中指挥自身超额则直接在对话框告知用户）。
3. **五层「零沉默主动找人」保障**：
   - ① 崩溃遗留孤儿中间态（`verifying`/`merging`/`working`）重启自动续接；
   - ② 任何无在跑任务且未完成的静默停滞（如跳过前置任务引发 `blocked_dependency`）一律强制转为显式 `waiting_human` 闸门；
   - ③ 向 `Discuss` 推送短唤醒指令（全文落盘 `handoff/latest-gate.md`），用 OSC 7501 / 终端输出校验指挥真正醒来，吞回车时 6s 自动补发回车（最多 3 次）；
   - ④ 若指挥自身超额暂停、`Discuss` 已关闭或 3 次唤醒未响应，自动在所有已连客户端（Mac + iPhone）弹出 `wf_gate_alert` 操作面板 + OSC 777 系统横幅通知；
   - ⑤ 底部看板 `board.watch` 每 6s 巡检 `wf_daemon` 存活并在异常退出时自动拉起。
4. **需求变更（CR）与返工停滞熔断**：`Submit Change Request (CR)…` 冻结新派发并生成 `CR-NNN.md` 与 DAG 影响分类。`unfreeze` 支持热同步更新后的 `01-spec.md` 和 `02-plan.json`，保留已完成任务和在途 worktree。默认 `max_rounds = 3` 指每个任务共 3 次自动写码机会，即首次实现加最多 2 次返工。默认连续 2 轮归一化报错签名相同即提前熔断。
5. **已关工作区恢复、安全清理与一键放弃**：未完成任务的工作区若被关闭，`wf` 选单（`Show Runs Status…` / `Open Progress Board…` / `wf reopen`）自动重建工作区与现场；`Cleanup Completed Run…` 强制校验 `done`/`aborted`、等待空闲 daemon 退锁并验证需求分支已推回原仓库（清理 `mode=all` 时同步关闭残留看板与后台块）；`Abort & Discard Run…`（首项 `Cancel` 防误触）一键停 daemon、关看板与工人窗、删 `~/aiw` 与 `~/.aiworkflow` 对应目录并销毁专属 Rex workspace。

### 运行预算

`max_total_invocations` 默认 40 次，`max_run_seconds` 默认 14,400 秒，各设为 `0` 表示该项不限。时间只按模型调用和测试的实际运行计入 `state.json` 的 `busy_seconds`，并行时重叠区间只计一次。讨论、等待人工输入、守护进程停止以及单独运行 `setup_cmd` 的时间排除在外。

任一额度用完后派发停在 `budget` 闸门，提供 `extend_budget` 和 `abort`。`wf resolve run_dir="<运行目录>" action=extend_budget` 为有上限的次数和时间各追加一份原额度，继续被拦下的步骤，保留当前任务轮次。

---

## 5. `wf` 菜单与命名规范

在任意 Rex 终端输入 `wf`：
1. `New Requirement…`
2. `Open Progress Board…`
3. `Show Runs Status…`
4. `Review Plan & Complexity…`
5. `Approve Plan & Dispatch…`
6. `Override Model for Role…`
7. `Resolve Waiting Gate…`
8. `Submit Change Request (CR)…`
9. `Resume Orchestrator Daemon…`
10. `Accept & Push Branch Back…`
11. `Cleanup Completed Run…`
12. `Abort & Discard Run…`

标题统一命名（全程 `<work>` 大头，防窄屏截断）：
- Workspace / Session 与 `wf` 选单标题：`<work> · <project>`
- 主驾驶舱标签页：`<work> : Discuss`（上方 `discuss` + 下方动态高度 `<current_work> : board` 分屏）
- 开发阶段实时流式标签页：`<work> : <T1>:code_complex` / `<work> : <T2>:code_simple`（仅写码期间可见，跑完或重派新一轮时自动关闭旧窗）
- 人工接管标签页：`<work> : <T1>:Escalate`（退出后自动关闭并续跑测试与审查）

## 6. 回归测试与批次边界

从待测仓库或 worktree 根目录运行离线入口。全量运行包含 **125 项**，自动加载 `tests/unit/*.lua`，通过 `loadfile` 检查 `lua/`、`rex/` 和 `tests/` 下的 Lua 文件，并校验全程零真实 Rex 会话泄漏。测试使用临时目录、假程序和桩函数隔离真实的 Rex 会话、模型与网络。

```sh
rex do "$PWD/tests/run_tests.lua"
```

端到端测试使用假模型和临时配置，在真实 Rex 服务上创建测试会话和窗格。`tests/run_e2e.lua` 覆盖 1 项基础全链路，`tests/run_gates_e2e.lua` 覆盖 16 项闸门和工作流场景。两个入口默认在产生副作用前拒绝运行，仅在专用的独立 Rex 服务上按需启用。

```sh
WF_ALLOW_LIVE_REX=1 rex do "$PWD/tests/run_e2e.lua"
WF_ALLOW_LIVE_REX=1 rex do "$PWD/tests/run_gates_e2e.lua"
```

### 批次边界

第 1 批改动覆盖测试隔离、送审与提交一致性、结果校验、失败识别与运行预算，以及交付把关。其余 64 条发现留待第 2–5 批，涉及状态锁与并发、清理与目录归属、暂停与重试、额度与移交、看板显示。手动和自动换模型的轮次计数归第 4 批。第 1 批对两个端到端入口仅做语法检查。
