# oh-my-aiworkflow v2 — 开发记忆、实测避坑与归档记录（MEMORY）

本文件完整汇总从零设计、本机三家 CLI + Rex 1.0.1 实测以及多轮真实生产项目全流程交付中沉淀的技术边界与避坑结论，供 `/compact` 压缩后或新会话直接零损耗续接。

---

## 1. 当前环境与正式部署状态（截至 2026-12-31）

- **正式仓库路径（`main` 分支已部署激活）**：`/Users/adrian/Documents/oh-my-aiworkflow`
- **仓库变更协作铁律（强制 PR 流程）**：
  - 后续对 `/Users/adrian/Documents/oh-my-aiworkflow` 的任何改动，**一律从 `main` 新建独立功能分支、跑通全量自动化回归测试后推送分支并提交 GitHub PR 等用户审阅合并，严禁直接推送 `main`**。
- **旧版 v1 归档与清理状态**：
  - 旧版历史已 100% 归档于 `archive/v1-main`（`02284fa`）、`archive/v1-task-parallel` 与 GitHub 远端标签 `v1-final`（`085d62b`，含替换前未提交的 `docs/decisions.md`）。
  - 旧版部署残留（`~/.claude/skills/aiw`、`~/.local/bin/aiw`、`~/.aiworkflow/board.json` 及已合并的 v1 旧测试缓存）与暂存目录均已彻底清理。
- **本机已激活入口**：
  - `~/.config/rex/init.lua`：单行 `dofile("/Users/adrian/Documents/oh-my-aiworkflow/rex/init.lua") -- oh-my-aiworkflow`（**0 全局快捷键绑定**，**16 个 `wf_*` action**）
  - `~/.local/bin/wf` -> `/Users/adrian/Documents/oh-my-aiworkflow/bin/wf`（POSIX `readlink` 解软链；无参 `wf` 直接调 `rex do wf_menu cwd="$PWD"`）
- **当前角色默认模型与红线配置（`config/models.toml` & `roles/*.md`）**：
  - **指挥组（`discuss` / `plan` / `triage` / `summary`）**：默认 **`agy_carbon`**（`gemini-4-carbon-high`），第一备选 **`claude_opus`**（`claude-opus-5-6`, `xhigh`）。
  - **开工前方案与难度独立评审（`plan_review`）**：默认 **`claude_fable`**（`claude-fable-5-2`, `xhigh`），备选 **`claude_opus`**（`claude-opus-5-6`, `xhigh`），强制 `fresh_session = true` 全新零记忆只读会话 + `require_plan_review = true` 硬门禁。
  - **调研 / 写码 / 代码审查**：`research = claude_sonnet`；`code_complex = agy_neon`；`code_simple = codex_sol`（`xhigh`）；`review = codex_astra`（`high`，强制 `fresh_session = true`）。
  - **超额不降级红线**：`auto_fallback_on_quota = false`、`auto_fallback_conductor_quota = false`；任意角色超额绝不静默降级模型或思考强度，立即卡停通知指挥再向用户请示（指挥自身超额直接通知用户）。
  - **Harness Engineering 角色工程护栏（借鉴 `@poteto` / `pstack`）**：
    1. **Deslop 去脏代码三条红线**（`code.md` + `review.md`）：禁把被测核心逻辑 Mock 掉的自嗨假单测（测外部行为契约）、禁静默吞异常与针对测试硬编码的创可贴特判（修根因）、禁业务代码 PR 流水账废话注释与僵尸代码块；
    2. **缺陷修复“先红后绿”复现门禁**（`plan.md` + `plan_review.md` + `code.md`）：Bug 修复子任务必须在 `test_points` 与实现中包含修复前失败（Red）、修复后通过（Green）的回归复现断言；
    3. **物理行为实证（Prove It Works）**（`code.md` + `summary.md`）：`result-<N>.md` 与 `03-summary.md` 必须附关键行为真实运行输出摘要与上下游核心不变式未受损确认；
    4. **Review-to-Lint 防回归棘轮建议**（`summary.md`）：发生返工（`round > 1`）或审查抓出共性隐患时，在 `03-summary.md` 提炼 ≤10 行可固化进业务仓测试/Lint/`accept_cmd` 的确定性检查建议。
- **多端连接结构**：Mac mini (`adrian’s Mac mini m2pro`) 运行 Rex Server `1.0.1`（API rev 31）及本地 Rex.app `1.0.2`；MacBook Air (`adrians-mac-air-m4`, 186 列) 与配对 iPhone (`ios`, 42 列) 同时接入同一 Server，Air 端已开启 **Settings → General → Remote Control**。
- **真实生产项目验证情况**：已在 `Project_My_Daily_News` 连续完成 `日报优化`、`早报优化`、`早报容量调优`、`午报问题` 四轮真实交付。

---

## 2. 本机实测确认的硬性平台边界与踩坑修复

### A. Rex 1.0.1（API rev 31）真实契约
1. **不存在的 API（严禁使用）**：
   - 无 `rex.block("label")` 句柄语法 → 统一走 `lua/rex_compat.lua` 的 `list_blocks` + `rex.block.call`。
   - 无 `com.superlogical.terminal.input` → 用 `rex send` + `rex send-key enter` 或 `block.event` / `terminal.write`。
   - `com.superlogical.terminal.format` 无 `area` 参数 → 用 `trim = true` + `max_bytes`。
   - 无 `rex.exec.session`、无 `rex.profile`、`rex resize` CLI 未实现（调整分屏比例必须调服务端 RPC **`session.resize_pane`**）、纯 **Lua 5.1**（无 `bit`/`utf8`/`buffer`/`string.pack`/`table.move`），且禁用 `io.popen` / `os.execute`。
2. **两个 Lua 运行时严格隔离**：
   - `init.lua`（`rex.action`）能用 `rex.ui.input` / `rex.ui.pick`（多端弹窗先答先得），限时 30s（不含等用户输入），**不能**用 `rex.on`/`rex.every`/`rex.sleep`；嵌套弹窗必须调本地 Lua 函数，**不能**走 `rex.invoke`。
   - `rex do` 脚本能用 `rex.on`/`rex.every`/`rex.after`/`rex.sleep` 且 `io.write` + `io.flush()` 实时流式直通终端 PTY（返回 `nil` 时无尾部 JSON 输出），**不能**直接调 `rex.ui.*`，但可通过 `rex.exec.start({ rex_bin, "do", "<action_name>", ... }, { detach = true })` 触发服务端 action 弹窗。
3. **跨 Session 操作与后台守护进程陷阱**：
   - 任何跨 session 调用（含 `new_window`、`new_split`、`resize_pane`、`new_block`、`detach_block`、`list_blocks`、`program_status`、`block.close`、**`session.destroy`**）若目标 `session_id ~= rex.session_id`，必须先 `session.attach`，否则报 `409 conflict`。
   - 后台拉起 `wf_daemon` 必须显式传 `rex do -s <session_id>`（且必须在 `session_id` 已确认存活或重建之后再拉起！）。
   - CLI 触发 action 时 `ctx.client_id` 依然非空，只有 `ctx.origin == "palette" or ctx.origin == "key"` 才能调 `rex.client.queue`。
4. **精确 Schema、动态分屏高度、窗口生命周期与现场恢复坑**：
   - `session.create` 用 `initial_windows` + `window_label`；`session.new_window` 用 `window_label`；`session.new_split` 用 `anchor_id` + `ratio`（0..1，`before` 所占比例）；`session.move_block` 用 `anchor_block_id`；`session.resize_pane` 用 `direction` + `before_block_id` + `after_block_id` + `ratio`。
   - **看板动态分屏高度（`session.resize_pane`）避坑**：
     - `session.resize_pane` 即使传入相同 `ratio` 也会递增 `revision` 并广播 `session_view_changed`！因此 `board.watch` 只在**所需内容行数变化、GUI 客户端首次挂载或宽窄屏模式切换且当前行数偏差 > 1 行**时才调用 `resize_pane`（日常稳态绝不重复调用，也不会把用户手动拖拽的分屏条抢回去）。
     - 在未聚焦标签页重建看板时，新建块的 `sz.desired` 可能尚未到达，通过 `session.view` 中 `anchor` 块的 `rect[4]` 反推 `anchor_sz.rows / rect[4]` 可零竞态算出窗口真实总行数；加 `+0.45` 行偏置可避免 Rex 像素整除截断把 8 行目标砍成 7 行。
   - **`rex.layout.block{ flavor = ..., options = ... }` 返回 `{ block = { flavor = ..., options = ... } }`**！调 `session.new_block` 创建 `detached` 隐藏块时必须取 **`layout.block.options`**。
   - **同 `Discuss` 窗口连续开新需求、选单过滤与已关工作区恢复**：
     - `wf new repo=<路径> work=<新需求> reuse_discuss=true` 仅按**同一 `discuss_block_id` 窗格**继承指挥自身 override（绝不跨需求继承工人的临时 override），并自动将同一窗格前序未开工的纯讨论壳（`stage == "discuss"`, `cloned == false`, 0 子任务）归档为 `done`。
     - 日常操作选单与 `wf list` 默认启用 `active_only = true` 隐藏 `done`/`aborted` 历史任务，选单标题统一为 `<work> · <project>`（`<work>` 大头防手机窄屏截断）；未完成需求的 Rex session 若已关闭，`wf` 选单与 `wf reopen` 会自动重建工作区拉起 `Discuss` + `board` 恢复现场。
     - 人工冻结暂停（`action=pause`，`waiting_kind="paused"`）与指挥额度耗尽软停机锁（`action=pause_conductor`，`conductor_paused=true`）严格分离，人工暂停不锁死指挥切换。
5. **终端渲染、多端尺寸与 macOS PTY 缓冲坑**：
   - **交互式 TUI 禁发 wf-wrap OSC 7501 子记录**：`wf-wrap --interactive` 绝不能发 `state=working` 子记录，且必须前台运行 `"$@"`。
   - **VT100 右边缘 `pending_wrap` + `\27[K` 擦除坑**：看板绘制宽度固定取 `sz.columns - 1`，避免 `\27[K` 擦掉右边框（`┐`/`│`/`┘`）。
   - **iPhone (42 列) + MacBook Air (186 列) 同连自适应**：手机端接入会把共享 PTY 列宽改为 `42`，`board.lua` 严格按 `sz.columns - 1` 渲染（`< 92` 列自动切双行紧凑卡片、列宽变化时发 `\27[2J\27[H` 清残影、高度取 `sz.desired[*].rows` 最小值）。
   - **macOS PTY 1024 字节 `MAX_CANON` 行缓冲上限**：`handoff.lua` 统一将完整上下文写入 `handoff/latest-gate.md`（或 `latest-completion.md`），仅向 `Discuss` 发送 <300 字节的短唤醒指令。
   - **POSIX `/bin/sh` 函数变量全局污染坑**：`bin/wf-wrap` 中 `write_meta()` 的局部变量统一加 `wm_` 前缀。

### B. 三家 CLI（`claude 2.1.358` / `codex 0.180.0` / `agy 1.6.5`）实测要点
1. **Claude Code**：`--add-dir` 是可变参数，prompt 前**必须加 `--`**；父目录信任不跨新建 `.git` 仓库边界（用原目录讨论 + 延迟 clone 彻底避开）；无头实时流用 `--output-format stream-json --verbose`（配合 `--json-schema` 时结构化结果同时出现在 `StructuredOutput` tool input 与尾部 `structured_output`）；精确型号 `claude-fable-5-2`（`--effort xhigh`）与 `claude-opus-5-6`（`--effort xhigh`）已实测通过；对零记忆独立评审角色（`plan_review`、`review`）强制传 **`--no-session-persistence`** 并剥离 `session_id`/`--resume`，确保即便指挥与评审同模型也 100% 零记忆冷启动。
2. **AGY**：`-p` 必须写成 **`-p=<prompt>`**；精确型号 `gemini-4-neon-high`、`gemini-4-carbon-high`；`--settings '{"trustedWorkspaces":["<精确cwd>"]}'` 免信任弹窗；无头实时流用 `--output-format stream-json`（进度事件为 `event="step_update"`，最终结果为 `event="result"` 下的 `result.{conversation_id,status,response,structured_output}`）。
3. **Codex**：无头实时流 `codex exec --json`（首行 `thread.started.thread_id`，转交互 `codex resume --include-non-interactive <id>`）；`--output-schema` 要求 **`properties` 中每个键都必须列入 `required`**（可选字段用 `["string", "null"]`）。

---

## 3. 全套自动化回归测试（共 33 项，全部 0 失败）

```sh
# 1. Rex 配置静态检查（期望 bindings: 0, actions: 16, 0 error）
rex config check

# 2. 单元测试（16 项：TOML、报错签名、DAG/锁文件/冻结、CR、模型切换/严格不降级/零记忆 CLI 参数、熔断+方案难度评审重算、worktree 生命周期、wf-wrap、越界、中文 UTF-8、state 并发锁合并、看板宽屏+41列手机窄屏+动态高度比例+PR 评审专行渲染、三家 CLI stream-json 解析与实时动作格式化、角色契约 Deslop/先红后绿/物理实证/防回归棘轮检查）
rex do /Users/adrian/Documents/oh-my-aiworkflow/tests/run_tests.lua

# 3. 基础全链路 E2E（1 项：T1 || T2 -> review/triage/reject -> FF+rebase -> T3 -> summary -> push-back）
rex do /Users/adrian/Documents/oh-my-aiworkflow/tests/run_e2e.lua

# 4. 全量闸门、移交、开工前零记忆方案评审、超额卡停、零沉默与窗口恢复 E2E（16 项：
#    A 工人超额卡停与手动切换、B 显式开启自动降级策略校验、C CR 冻结/解冻、D 停滞熔断、E 合并冲突返工、
#    F rebase 合并重测失败返工、G 越界/锁文件/预算/崩溃恢复、H 实时后台 wf_daemon + OSC 7501 + 锁释放、
#    I CLI 全命令 + 延迟 clone + 非 git + 空目录 + cleanup 退锁等待 + discard 关工作区、
#    J 中途切换指挥记忆/文档交接 + 在跑工人接管 + ACK 关旧窗、K 新指挥未写 ACK 崩溃自动回滚、
#    L 指挥超额软停机 + 硬锁切换 + 恢复排空队列、
#    M 全闭环 wf review-plan -> wf start -> 并行写码 -> 审查偶发故障自愈 -> 自动推回原仓库 stage=done、
#    N 零沉默保障：孤儿 verifying 自愈 + 跳过依赖死锁转显式闸门 + Discuss 吞回车自动补发直到指挥确认响应、
#    O 同窗口连续新任务：wf new reuse_discuss=true 按窗格继承指挥模型并归档旧讨论壳 + 自动关旧看板与残留块 + 动态紧凑分屏 + 已关工作区自动重建恢复、
#    P 开工前零记忆 plan_review 门禁：拦截未评审直接 wf start + claude_fable 超额不降级立即卡停上报指挥 + 人工批准切 claude_opus/xhigh + 同模型 --no-session-persistence 零记忆冷启动 + 难度错配审查与修订后同步归档）
rex do /Users/adrian/Documents/oh-my-aiworkflow/tests/run_gates_e2e.lua
```

---

## 4. 旧版 v1 归档与回溯记录

- 旧版 v1 已完整归档于本仓库 `archive/v1-main`、`archive/v1-task-parallel` 分支及远端 `v1-final` Git 标签（如需查阅旧版设计或脚本，可随时通过 `git show v1-final:docs/decisions.md` 或 `git log archive/v1-task-parallel` 无损读取）。
