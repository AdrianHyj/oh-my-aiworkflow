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
  - **独立总审组（`arbiter` = `plan_review` + `review_arbiter` 双任务联动）**：默认 **`claude_fable`**（`claude-fable-5-2`, `xhigh`），备选 **`claude_opus`**（`claude-opus-5-6`, `xhigh`），强制 `fresh_session = true` 全新零记忆只读会话。承担两项职责：① 开工前方案与难度评审（`plan_review`，`require_plan_review = true` 硬门禁）；② 第 3 次代码审查仍未通过时的超轮次防扩散仲裁与第 4 轮**总审锁定核销模式（Locked-Checklist Mode）**重定（`review_arbiter`，遵循 `@poteto` 工程护栏并支持 `arbiter_takeover` 动态接管复审）。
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

## 3. 回归测试

### 日常开发与验收

在当前仓库或 worktree 根目录运行 **125 项离线测试**（配合 `rex config check` 静态检查 `bindings: 0, actions: 16, 0 error`，并在结束时强制校验零真实 Rex 会话泄漏）。保持命令使用 `"$PWD"`，确保加载当前 worktree 的代码和测试。在 Rex 的 Lua 环境中使用带归属标记的临时目录、假模型程序和桩函数隔离测试。

```sh
rex config check
rex do "$PWD/tests/run_tests.lua"
```

离线入口包含 17 项核心回归（覆盖 TOML、DAG、CR、模型切换/严格不降级/零记忆 CLI 参数、方案难度评审重算、worktree、`wf-wrap`、状态锁合并、看板动态高度比例与 `PR` 评审专行、流式输出、全仓 Lua 语法检查以及角色契约 Deslop/先红后绿/物理实证/防回归棘轮检查），外加自动加载的 `tests/unit/*.lua`（108 项测试，覆盖隔离支架与零建窗泄漏、候选树、审查裁决与原地重试、独立总审超轮次防扩散仲裁与总审锁定核销模式、失败识别/0-token 启动网络瞬断阶梯退避与预算、交付闸门）。

### 专用 Rex 服务上的端到端测试

`tests/run_e2e.lua` 的 1 项测试覆盖基础分发、合回、汇总与推回。`tests/run_gates_e2e.lua` 的 16 项测试（A–P）覆盖额度超额卡停与切换、CR 冻结、合并重测、真实后台守护进程、CLI 推回与清理检查、指挥移交 ACK 与回滚、开工前零记忆 `plan_review` 门禁、无人值守闭环、零沉默唤醒、同窗连续新需求清理及已关工作区恢复。两者使用假模型和临时配置，在真实 Rex 服务上创建测试会话。两个入口默认在产生副作用前拒绝运行。仅在专用的独立 Rex 服务上，从当前 worktree 根目录显式开启。

```sh
WF_ALLOW_LIVE_REX=1 rex do "$PWD/tests/run_e2e.lua"
WF_ALLOW_LIVE_REX=1 rex do "$PWD/tests/run_gates_e2e.lua"
```

第 1 批验收只执行离线入口。沙箱无法连接 Rex 时，在结果报告中记录错误，由编排器在沙箱外执行同一离线命令。

---

## 4. 第 1 批验收、恢复与交付

- 任务内 `accept_cmd` 通过后重新采集送审候选树，提交前核对同一棵树。需求分支交付前再按项目 `test_cmd` 全量验收，验收信息写入 `state.json` 的 `acceptance`。未配置命令时在告警和汇总写「未配置全量测试」。
- `partial_delivery` 表示至少完成一项且有跳过项。可 `retry` 恢复跳过任务，或 `accept` 部分交付后继续。`nothing_delivered` 表示完成数为 0，只提供 `retry` 和 `abort`。
- `acceptance_failed` 停在全量测试失败、超时或配置错误，可重试验收，或在验收基线有效时接受现状。验收前分支或工作树校验失败时先修复，再重试。`summary_failed` 表示汇总生成或归档经重试仍失败，或交付前发现有效汇总缺失，可重试或接受缺少有效汇总。上述闸门均可用 `abort` 终止。
- 用 `wf resolve run_dir="<运行目录>" action=accept` 确认闸门，接受记录写入状态，并在有可归档的汇总时写入汇总。自动推回、`wf push-back` 和菜单都要求所有任务结束、至少完成一项、接受任何跳过项、有有效验收和汇总（或相应确认），并且没有在跑的调用、人工接管、并发推回、派发冻结或指挥暂停。验收后需求分支在 `docs_dir` 以外有变更，或历史偏离验收基线，需重新验收。
- 自动推回用 `auto_push_back_on_complete`，自动关闭已结束的工人窗用 `auto_close_finished_workers`。两者独立于完成提示 `auto_prompt_on_complete`。
- `max_run_seconds` 以 `busy_seconds` 为准，只累计模型调用或测试在运行的时间。并行区间只计一次，讨论、等人、守护进程停止和单独运行 `setup_cmd` 的时间排除在外。遇到 `budget` 闸门可用 `wf resolve run_dir="<运行目录>" action=extend_budget` 为设有上限的 `max_total_invocations` 和 `max_run_seconds` 各追加一份原额度并续跑被拦下的步骤，也可选 `abort`。
- 默认 `max_rounds = 3` 指首次写码加至多两次自动返工。换模型时的轮次计数留到第 4 批。其余 64 条发现留待第 2–5 批，范围见 [PRD 的批次边界](PRD.md#批次边界)。

---

## 5. 旧版 v1 归档与回溯记录

- 旧版 v1 已完整归档于本仓库 `archive/v1-main`、`archive/v1-task-parallel` 分支及远端 `v1-final` Git 标签（如需查阅旧版设计或脚本，可随时通过 `git show v1-final:docs/decisions.md` 或 `git log archive/v1-task-parallel` 无损读取）。
