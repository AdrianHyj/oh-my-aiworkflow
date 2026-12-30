# oh-my-aiworkflow v2 (Rex-native Lua Orchestrator)

围绕 **Rex 1.0.1（Lua 5.1 + OSC 7501 + OSC 777）** 从零设计的 7 阶段多模型协作工作流：**需求 → 讨论 → 分拆 → 分发 → 工作 → 检验 → 汇总**。

详细规范与实测记忆见：
- [docs/PRD.md](docs/PRD.md) — 完整产品需求、架构原则、7 阶段契约、模块清单与五大可靠性机制
- [docs/MEMORY.md](docs/MEMORY.md) — Rex 1.0.1 / Claude / Codex / AGY 实测边界、踩坑修复与旧仓替换步骤

## 核心特性

- **确定性 Lua 状态机 + 默认零干预闭环**：确认需求后由 `wf start` 一键驱动分拆、延迟克隆、并行 `git worktree` 派发、工人超额自动降级、确定性 `accept_cmd` 测试、独立审查与裁决、安全 rebase 合回、`03-summary.md` 归档及本地原仓库分支推回，同时支持在同一 `Discuss` 窗口通过 `wf new ... reuse_discuss=true` 连续发起新需求并保留全套 `wf` 分步命令供手动调用。零 Python 依赖。
- **主驾驶舱看板 + 旧窗自动清理 + 开发窗格实时可读流**：`<work> : Discuss` 下方常驻无闪烁方框进度看板（展示 4 步流水线与活跃 Agent 动作，自适应桌面宽屏与 iPhone 42 列窄屏，每次开启新需求自动关闭同窗旧看板与残留后台块）；开发编码期间保留独立标签页实时流式展示 `📖 读取` / `✏️ 修改` / `💻 命令` / `💭 思考`，写码结束或开启新一轮时自动收起旧窗，`review`/`triage`/`summary` 全程后台隐藏运行。
- **五层「零沉默主动找人」保障**：孤儿中间态自动恢复、依赖死锁转显式闸门、向 `Discuss` 指挥唤醒送达闭环确认（吞回车自动补发重试）、指挥超额或窗口关闭时自动弹 `wf_gate_alert` 跨端操作面板 + OSC 777 系统通知、看板反向守护自愈 `wf_daemon`。
- **统一指挥全套移交（ACK 握手 + 失败回滚）与双轨额度保护**：切指挥同步接管四项职责并等待新指挥写出 ACK 后才关旧窗；指挥自身超额则软停机排空在途工人并硬锁指挥切换，防半途失忆交接。

## 使用入口

在任意 Rex 终端运行：

```sh
wf
```

（无全局快捷键绑定；也可运行 `wf start`、`wf new ... reuse_discuss=true`、`wf plan`、`wf board`、`wf status` 或通过 Rex 命令面板搜索 `Workflow`。）

## 安装与测试

```sh
./install.sh --dry-run                 # 预览安装路径
./install.sh && rex config reload      # 安装 loader 与 ~/.local/bin/wf 并重载

rex do tests/run_tests.lua             # 15 项单元与集成测试
rex do tests/run_e2e.lua               # 基础全链路 E2E 测试
rex do tests/run_gates_e2e.lua         # 15 项闸门、移交 ACK/回滚、指挥超额恢复、零干预全闭环、零沉默唤醒与新旧任务看板清理 E2E 测试
```
