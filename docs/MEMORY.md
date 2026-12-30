# oh-my-aiworkflow v2 — 开发记忆、实测避坑与替换清单（MEMORY）

本文件完整汇总从零设计、本机三家 CLI + Rex 1.0.1 实测以及两轮真实生产项目（`Project_My_Daily_News/日报优化` 与 `Project_My_Daily_News/早报优化`）全流程跑通中沉淀的技术边界与避坑结论，供 `/compact` 压缩后或新会话直接零损耗续接。

---

## 1. 当前环境与落盘状态（截至 2026-12-30）

- **正式仓库路径（v2 已激活在 `main` 分支）**：`/Users/adrian/Documents/oh-my-aiworkflow`
- **旧版 v1 归档分支与标签（100% 完整保留）**：
  - `archive/v1-main`（`02284fa`，原 v1 `origin/main`）
  - `archive/v1-task-parallel` 与标签 `v1-final`（`085d62b`，含替换前 `task-parallel` 分支及未提交的 `docs/decisions.md` 增量）
- **本机已激活入口**：
  - `~/.config/rex/init.lua`：单行 `dofile("/Users/adrian/Documents/oh-my-aiworkflow/rex/init.lua") -- oh-my-aiworkflow`（**0 全局快捷键绑定**，**15 个 `wf_*` action**）
  - `~/.local/bin/wf` -> `/Users/adrian/Documents/oh-my-aiworkflow/bin/wf`（POSIX `readlink` 解软链；无参 `wf` 直接调 `rex do wf_menu cwd="$PWD"`）
- **多端连接结构**：Mac mini (`adrian’s Mac mini m2pro`) 运行 Rex Server `1.0.1`（API rev 31）及本地 Rex.app `1.0.2`；MacBook Air (`adrians-mac-air-m4`, 186 列) 与配对 iPhone (`ios`, 42 列) 同时接入同一 Server，Air 端已开启 **Settings → General → Remote Control**。
- **真实生产项目试跑完成情况（两轮均已 `stage = "done"` 并合入线上 `develop`）**：
  1. **`Project_My_Daily_News/日报优化`**：完整跑通 `T1 || T2 -> T3`（含 `codex_astra` 审查抓出真实线上 6 栏 RSS 兼容 Blocker、`CR-001` 热更新 `01-spec.md`/`02-plan.json`、`codex_sol` 真实额度耗尽切换、rebase 合并重测、全仓 1,487 项 `pytest` 通过），`aiw/日报优化`（`9adc088`）已推回 `/Users/adrian/Documents/Project_My_Daily_News` 并清理临时 clone，审计日志与 `03-summary.md` 保留在 `~/.aiworkflow/Project_My_Daily_News/日报优化/`。
  2. **`Project_My_Daily_News/早报优化`**：在同一 `日报优化 · Project_My_Daily_News` 工作区的 `Discuss` 窗格内连续发起第二个真实需求，完成 4 个子任务（`T1 || T3 -> T2 -> T4`，23 个涉及文件完全互斥）：经历并发 `loadCodeAssist: EOF` 瞬时断连主动唤醒指挥请示、跨模型切 `codex_astra` 续跑并完成 `summary`，自动推回本地原仓库分支 `aiw/早报优化`（`e1c3760`）、自动唤醒指挥汇报并清理临时 clone/worktree，现已正式合入原仓库并推送 `origin/develop`（`99c68e5`）。
- **旧版 v1 历史记录**：`~/.aiworkflow/Project_My_Daily_News/{content-quality,podcast-loudness,background.md,project.toml}` 与 `~/aiw/Project_My_Daily_News/{content-quality,podcast-loudness}` 原样未动（被 `schema_version == 2` 默认过滤隐藏）。

---

## 2. 本机实测确认的硬性平台边界与踩坑修复

### A. Rex 1.0.1（API rev 31）真实契约
1. **不存在的 API（严禁使用）**：
   - 无 `rex.block("label")` 句柄语法 → 统一走 `lua/rex_compat.lua` 的 `list_blocks` + `rex.block.call`。
   - 无 `com.superlogical.terminal.input` → 用 `rex send` + `rex send-key enter` 或 `block.event` / `terminal.write`。
   - `com.superlogical.terminal.format` 无 `area` 参数 → 用 `trim = true` + `max_bytes`。
   - 无 `rex.exec.session`、无 `rex.profile`、纯 **Lua 5.1**（无 `bit`/`utf8`/`buffer`/`string.pack`/`table.move`），且禁用 `io.popen` / `os.execute`。
2. **两个 Lua 运行时严格隔离**：
   - `init.lua`（`rex.action`）能用 `rex.ui.input` / `rex.ui.pick`（多端弹窗先答先得），限时 30s（不含等用户输入），**不能**用 `rex.on`/`rex.every`/`rex.sleep`；嵌套弹窗必须调本地 Lua 函数，**不能**走 `rex.invoke`。
   - `rex do` 脚本能用 `rex.on`/`rex.every`/`rex.after`/`rex.sleep` 且 `io.write` + `io.flush()` 实时流式直通终端 PTY（返回 `nil` 时无尾部 JSON 输出），**不能**直接调 `rex.ui.*`，但可通过 `rex.exec.start({ rex_bin, "do", "<action_name>", ... }, { detach = true })` 触发服务端 action 弹窗。
3. **跨 Session 操作与后台守护进程陷阱**：
   - 任何跨 session 调用（含 `new_window`、`new_split`、`new_block`、`detach_block`、`list_blocks`、`program_status`、`block.close`、**`session.destroy`**）若目标 `session_id ~= rex.session_id`，必须先 `session.attach`，否则报 `409 conflict`。
   - 后台拉起 `wf_daemon` 必须显式传 `rex do -s <session_id>`，否则会继承调用方终端的 `$REX_BLOCK` 监听错 session。
   - CLI 触发 action 时 `ctx.client_id` 依然非空，只有 `ctx.origin == "palette" or ctx.origin == "key"` 才能调 `rex.client.queue`。
4. **精确 Schema、窗口生命周期与多任务接替坑**：
   - `session.create` 用 `initial_windows` + `window_label`；`session.new_window` 用 `window_label`；`session.new_split` 用 `anchor_id` + `ratio`（0..1，`before` 所占比例）；`session.move_block` 用 `anchor_block_id`。
   - **`rex.layout.block{ flavor = ..., options = ... }` 返回 `{ block = { flavor = ..., options = ... } }`**！调 `session.new_block` 创建 `detached` 隐藏块时必须取 **`layout.block.options`**（顶层 `layout.options` 为 `nil`）。
   - 隐藏已在跑窗口用 `session.detach_block`；`session.float_block` 不支持 `detached` 块，显形 `detached` 块必须用 `session.move_block` 放到某个窗口块旁边。
   - **同 `Discuss` 窗口连续开启下一个需求时的旧看板/旧后台块残留坑**：
     - 用户在完成一个需求后，常会留在同一 `Discuss` 对话框直接开启下一个需求。新增 `wf new repo=<路径> work=<新需求> reuse_discuss=true`（自动绑定当前 `Discuss` 块并继承当前指挥 override，无需手工拼 `state.json`）。
     - `board.ensure_open(..., { restart = true })` 与 `find_stale_board_blocks` 按**窗口归属**精确清扫：凡在目标 `Discuss` 同一窗口内的旧看板、已被接替的已完成/终止需求的后台 `detached` 块（如 `<old_work> : summary` / `<old_work> : T*`）及无主的独立旧看板窗一律自动先关闭再开新看板；同时严格保留其他独立窗口中尚未接替的看板与活跃任务，互不误伤。
     - `daemon.lua` 在每次 `spawn_wrapped_run` 派发新任务/重试轮次前调用 `close_stale_task_panes` 清扫当前需求下非在跑的旧任务残留窗，并在 `Escalate` 退出时主动关闭已结束窗格。
   - **切勿擅自重命名用户既有 Session 标题**：遵循 Rex 规范，除非用户主动要求改 workspace 名，否则复用既有 `Discuss` 开启后续需求时保持原 workspace 名不变。
5. **终端渲染、多端尺寸与 macOS PTY 缓冲坑**：
   - **交互式 TUI 禁发 wf-wrap OSC 7501 子记录**：Claude / AGY 交互模式原生发 OSC 7501（空闲为 `state=done`），`wf-wrap --interactive` 绝不能发 `state=working` 子记录，且必须前台运行 `"$@"`。
   - **VT100 右边缘 `pending_wrap` + `\27[K` 擦除坑**：看板绘制宽度固定取 `sz.columns - 1`，避免光标停在最右列时被 `\27[K` 擦掉右边框（`┐`/`│`/`┘`）。
   - **iPhone (42 列) + MacBook Air (186 列) 同连自适应**：手机端接入会把共享 PTY 列宽改为 `42`，`board.lua` 严格按 `sz.columns - 1` 渲染（`< 92` 列自动切双行紧凑卡片、列宽变化时发 `\27[2J\27[H` 清残影、高度取 `sz.desired[*].rows` 最小值防顶栏滚出）。
   - **macOS PTY 1024 字节 `MAX_CANON` 行缓冲上限**：通过 `rex send` 向终端注入单行超 1024 字节长文本会被内核行缓冲截断甚至吞回车；`handoff.lua` 统一将完整上下文写入 `handoff/latest-gate.md`（或 `latest-completion.md`），仅向 `Discuss` 发送 <300 字节的短唤醒指令。
   - **POSIX `/bin/sh` 函数变量全局污染坑**：`bin/wf-wrap` 中 `write_meta()` 的局部变量统一加 `wm_` 前缀，避免覆盖外层全局 `interrupted=0`。

### B. 三家 CLI（`claude 2.1.358` / `codex 0.180.0` / `agy 1.6.5`）实测要点
1. **Claude Code**：`--add-dir` 是可变参数，prompt 前**必须加 `--`**；父目录信任不跨新建 `.git` 仓库边界（用原目录讨论 + 延迟 clone 彻底避开）；无头实时流用 `--output-format stream-json --verbose`（配合 `--json-schema` 时结构化结果同时出现在 `StructuredOutput` tool input 与尾部 `structured_output`）。
2. **AGY**：`-p` 必须写成 **`-p=<prompt>`**；精确型号 `gemini-4-neon-high`、`gemini-4-carbon-high`；`--settings '{"trustedWorkspaces":["<精确cwd>"]}'` 免信任弹窗；无头实时流用 `--output-format stream-json`（进度事件为 `event="step_update"`，最终结果为 `event="result"` 下的 `result.{conversation_id,status,response,structured_output}`）。
3. **Codex**：无头实时流 `codex exec --json`（首行 `thread.started.thread_id`，转交互 `codex resume --include-non-interactive <id>`）；`--output-schema` 要求 **`properties` 中每个键都必须列入 `required`**（可选字段用 `["string", "null"]`）。

---

## 3. 全套自动化回归测试（共 31 项，全部 0 失败）

```sh
# 1. Rex 配置静态检查（期望 generation >= 33, bindings: 0, actions: 15, 0 error）
rex config check

# 2. 单元测试（15 项：TOML、报错签名、DAG/锁文件/冻结、CR、模型切换/CLI 参数、熔断、worktree 生命周期、wf-wrap、越界、中文 UTF-8、state 并发锁合并、看板宽屏+41列手机窄屏对齐、三家 CLI stream-json 解析与实时动作格式化）
rex do /Users/adrian/Documents/oh-my-aiworkflow/tests/run_tests.lua

# 3. 基础全链路 E2E（1 项：T1 || T2 -> review/triage/reject -> FF+rebase -> T3 -> summary -> push-back）
rex do /Users/adrian/Documents/oh-my-aiworkflow/tests/run_e2e.lua

# 4. 全量闸门、移交、零干预、零沉默与多任务窗口清理 E2E（15 项：
#    A 工人超额手动切换、B 自动降级、C CR 冻结/解冻、D 停滞熔断、E 合并冲突返工、
#    F rebase 合并重测失败返工、G 越界/锁文件/预算/崩溃恢复、H 实时后台 wf_daemon + OSC 7501 + 锁释放、
#    I CLI 全命令 + 延迟 clone + 非 git + 空目录 + cleanup + discard 关工作区、
#    J 中途切换指挥记忆/文档交接 + 在跑工人接管 + ACK 关旧窗、K 新指挥未写 ACK 崩溃自动回滚、
#    L 指挥超额软停机 + 硬锁切换 + 恢复排空队列、
#    M 零干预无人值守全闭环 wf start -> 自动无头 plan -> 工人超额零轮次惩罚自动降级 -> 审查偶发故障自愈 -> 自动推回原仓库 stage=done、
#    N 零沉默保障：孤儿 verifying 自愈 + 跳过依赖死锁转显式闸门 + Discuss 吞回车自动补发直到指挥确认响应、
#    O 同窗口连续新任务：wf new reuse_discuss=true 继承指挥模型 + 自动关闭上一任务旧看板与残留后台块且不误伤其他窗口 + 子任务启动自动清扫残留旧任务窗）
rex do /Users/adrian/Documents/oh-my-aiworkflow/tests/run_gates_e2e.lua
```

---

## 4. 旧版 v1 归档与回溯记录

- 旧版 v1 已完整归档于本仓库 `archive/v1-main`、`archive/v1-task-parallel` 分支及 `v1-final` Git 标签（如需查阅旧版设计或脚本，可随时通过 `git show v1-final:docs/decisions.md` 或 `git log archive/v1-task-parallel` 无损读取）。
- 暂存目录 `/Users/adrian/Documents/AntiGravity/oh-my-aiworkflow-v2` 已在正式仓验证全绿后清理移除。
