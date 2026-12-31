# oh-my-aiworkflow v2 (Rex-native Lua Orchestrator)

围绕 **Rex 1.0.1（Lua 5.1 + OSC 7501 + OSC 777）** 从零设计的 8 阶段多模型协作工作流：**需求 → 讨论 → 分拆 → 方案与难度评审 → 分发 → 工作 → 检验 → 汇总**。

详细规范与实测记忆见：
- [docs/PRD.md](docs/PRD.md) — 完整产品需求、架构原则、8 阶段契约、模块清单与五大可靠性机制
- [docs/MEMORY.md](docs/MEMORY.md) — Rex 1.0.1 / Claude / Codex / AGY 实测边界、踩坑修复与旧仓归档记录

## 核心特性

- **确定性 Lua 状态机 + 开工前零记忆方案评审 + 超额严禁私自降级**：指挥（默认 `agy_carbon`，备选 `claude_opus`）完成方案与拆解后，强制先经 `wf review-plan` 启动全新零记忆独立评审（默认 `claude_fable` `xhigh`，备选 `claude_opus` `xhigh`）核查方案、拆解边界与决定写码模型的 `complexity` 难度评级；用户结合评审与拆解拍板后调 `wf start` 一键驱动延迟克隆、并行 `git worktree` 派发、确定性 `accept_cmd` 测试、独立代码审查与裁决、安全 rebase 合回、`03-summary.md` 归档及本地原仓库分支推回。**任意角色额度不足时绝不私自降级模型或思考强度，立即卡停通知指挥再向你汇报（指挥自身不足直接通知你）。** 零 Python 依赖。
- **动态高度看板 + `PR` 评审实时流水线 + 旧窗自动清理与现场恢复**：`<work> : Discuss` 下方常驻无闪烁方框进度看板（按内容行数动态调整分屏高度，实时展示 `PR` 方案评审专行 + 子任务 4 步流水线 + 活跃 Agent 实时动作与思考强度，自适应桌面宽屏与 iPhone 42 列窄屏，每次开启新需求自动关闭同窗旧看板与残留块，未完成工作区关闭后支持一键重建恢复）；开发编码期间保留独立标签页实时流式展示 `📖 读取` / `✏️ 修改` / `💻 命令` / `💭 思考`，写码结束自动收起。
- **五层「零沉默主动找人」保障**：孤儿中间态自动恢复、依赖死锁转显式闸门、向 `Discuss` 指挥唤醒送达闭环确认（吞回车自动补发重试）、指挥超额或窗口关闭时自动弹 `wf_gate_alert` 跨端操作面板 + OSC 777 系统通知、看板反向守护自愈 `wf_daemon`。
- **统一指挥全套移交（ACK 握手 + 失败回滚）与双轨额度保护**：切指挥同步接管四项职责并等待新指挥写出 ACK 后才关旧窗；指挥自身超额则软停机排空在途工人并保护交接现场。

## 使用入口

在任意 Rex 终端运行：

```sh
wf
```

（无全局快捷键绑定；也可运行 `wf review-plan`、`wf start`、`wf reopen`、`wf new ... reuse_discuss=true`、`wf plan`、`wf board`、`wf status` 或通过 Rex 命令面板搜索 `Workflow`。）

## 安装与测试

```sh
./install.sh --dry-run                 # 预览安装路径
./install.sh && rex config reload      # 安装 loader 与 ~/.local/bin/wf 并重载

rex do tests/run_tests.lua             # 15 项单元与集成测试
rex do tests/run_e2e.lua               # 基础全链路 E2E 测试
rex do tests/run_gates_e2e.lua         # 16 项闸门、移交 ACK/回滚、开工前零记忆方案难度评审、超额卡停、零沉默唤醒与窗口恢复 E2E 测试
```
