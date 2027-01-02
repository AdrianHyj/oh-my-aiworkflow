# oh-my-aiworkflow v2 (Rex-native Lua Orchestrator)

围绕 **Rex 1.0.1（Lua 5.1 + OSC 7501 + OSC 777）** 从零设计的 8 阶段多模型协作工作流：**需求 → 讨论 → 分拆 → 方案与难度评审 → 分发 → 工作 → 检验 → 汇总**。

详细规范与实测记忆见：
- [docs/PRD.md](docs/PRD.md) — 完整产品需求、架构原则、8 阶段契约、模块清单与五大可靠性机制
- [docs/MEMORY.md](docs/MEMORY.md) — Rex 1.0.1 / Claude / Codex / AGY 实测边界、踩坑修复与旧仓归档记录

## 核心特性

- **确定性 Lua 状态机 + 独立总审双任务把关（开工前方案评审 + 超 3 次审查防扩散仲裁）+ 超额严禁私自降级**：指挥（默认 `agy_carbon`，备选 `claude_opus`）完成方案与拆解后，先由全新零记忆**独立总审（`arbiter`：默认 `claude_fable` `xhigh`，备选 `claude_opus` `xhigh`）**执行**任务 ① 开工前方案与难度评审**（`wf review-plan`）；开工后若单个子任务连续 3 次代码审查仍未收敛，自动委派独立总审执行**任务 ② 超轮次防扩散仲裁与第 4 轮收敛方案重定**（`review_arbiter`），砍掉范围扩散项并将第 4 轮返工与复审切换为遵循 `@poteto` 工程护栏准则的**总审锁定核销模式（Locked-Checklist Mode）**（支持动态切由总审接管闭环复审）。**任意角色额度不足时绝不私自降级模型或思考强度，立即卡停通知指挥再向你汇报（指挥自身不足直接通知你）。** 零 Python 依赖。
- **动态高度看板 + `PR` 评审实时流水线 + 旧窗自动清理与现场恢复**：`<work> : Discuss` 下方常驻无闪烁方框进度看板（按内容行数动态调整分屏高度，实时展示 `PR` 方案评审专行 + 子任务 4 步流水线 + 活跃 Agent 实时动作与思考强度，自适应桌面宽屏与 iPhone 42 列窄屏，每次开启新需求自动关闭同窗旧看板与残留块，未完成工作区关闭后支持一键重建恢复）；开发编码期间保留独立标签页实时流式展示 `📖 读取` / `✏️ 修改` / `💻 命令` / `💭 思考`，写码结束自动收起。
- **五层「零沉默主动找人」保障**：孤儿中间态自动恢复、依赖死锁转显式闸门、向 `Discuss` 指挥唤醒送达闭环确认（吞回车自动补发重试）、指挥超额或窗口关闭时自动弹 `wf_gate_alert` 跨端操作面板 + OSC 777 系统通知、看板反向守护自愈 `wf_daemon`。
- **统一指挥全套移交（ACK 握手 + 失败回滚）与双轨额度保护**：切指挥同步接管四项职责并等待新指挥写出 ACK 后才关旧窗；指挥自身超额则软停机排空在途工人并保护交接现场。

## 使用入口

在任意 Rex 终端运行：

```sh
wf
```

（无全局快捷键绑定；也可运行 `wf review-plan`、`wf start`、`wf reopen`、`wf new ... reuse_discuss=true`、`wf plan`、`wf board`、`wf status` 或通过 Rex 命令面板搜索 `Workflow`。）

## 安装

```sh
./install.sh --dry-run                 # 预览安装路径
./install.sh && rex config reload      # 安装 loader 与 ~/.local/bin/wf 并重载
```

## 测试

日常回归在当前仓库或 worktree 根目录运行 **125 项离线测试**，其中一项检查 `lua/`、`rex/` 和 `tests/` 中所有 Lua 文件的语法，并在结束后校验运行期间未向真实 Rex 服务泄漏任何新会话。入口使用 Rex 的 Lua 环境，测试通过临时目录、假模型程序和桩函数隔离真实会话与模型调用。

```sh
rex do "$PWD/tests/run_tests.lua"
```

`tests/run_e2e.lua`（1 项）和 `tests/run_gates_e2e.lua`（16 项）使用假模型，在真实 Rex 服务上创建测试会话和窗格。两个入口默认在产生副作用前拒绝运行。仅在专用的独立 Rex 服务上，从待测 worktree 根目录按需启用。

```sh
WF_ALLOW_LIVE_REX=1 rex do "$PWD/tests/run_e2e.lua"
WF_ALLOW_LIVE_REX=1 rex do "$PWD/tests/run_gates_e2e.lua"
```

## 验收与交付

任务测试（`accept_cmd`）用于送审和合回前的校验。任务结束后，编排器在需求分支上执行项目的全量测试（`test_cmd`），再归档 `03-summary.md`。交付要求至少完成一个任务，所有任务均已完成或跳过，且没有在跑的调用、人工接管、派发冻结或指挥暂停。跳过任务、全量验收失败或缺少有效汇总需要用户确认。未配置全量测试会记入告警和汇总。验收后需求分支如有 `docs_dir` 以外的改动，须重新验收。

- `acceptance_failed` 处理全量测试失败、超时或项目配置错误。若工作树分支校验失败，先修复再用 `retry`。
- `summary_failed` 表示汇总生成或归档经自动重试后仍失败，或交付检查发现汇总无效。
- `partial_delivery` 表示至少完成一个任务，其余任务中有跳过项。`nothing_delivered` 表示没有任务完成，只提供 `retry` 和 `abort`。
- 闸门允许接受现状时，执行 `wf resolve run_dir="<运行目录>" action=accept`，确认会写入状态和可归档的汇总。也可用 `retry` 重跑对应步骤或用 `abort` 终止。

自动推回由 `auto_push_back_on_complete` 控制，自动关工人窗口由 `auto_close_finished_workers` 控制。关闭自动推回后，可在满足交付条件时执行 `wf push-back run_dir="<运行目录>"`，或从菜单选择 **Accept & Push Branch Back…**。

时间预算 `max_run_seconds` 按模型调用和测试的实际运行时间累计（`state.json` 的 `busy_seconds`），讨论、等人和守护进程停止的时间都排除在外。触发 `budget` 闸门时，执行 `wf resolve run_dir="<运行目录>" action=extend_budget`，为设有上限的调用次数和时间各追加一份原额度，继续被拦下的步骤。默认 `max_rounds = 3` 指每个任务自动流程中的 3 次写码机会，即首次实现加最多 2 次返工。

第 1 批之外的发现留待第 2–5 批处理，范围见 [PRD 的批次边界](docs/PRD.md#批次边界)。
