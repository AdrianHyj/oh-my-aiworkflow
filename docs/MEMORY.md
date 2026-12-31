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

## 3. 回归测试

### 日常开发与验收

在当前 worktree 根目录运行 **117 项离线测试**。保持命令使用 `"$PWD"`，确保加载当前 worktree 的代码和测试。在 Rex 的 Lua 环境中使用带归属标记的临时目录、假模型程序和桩函数隔离测试。

```sh
rex do "$PWD/tests/run_tests.lua"
```

离线入口保留原 15 项回归，覆盖 TOML、DAG、CR、模型命令、worktree、`wf-wrap`、状态、看板和流式输出等。新增 1 项全仓 Lua 语法检查，涵盖两个端到端文件。自动加载的 `tests/unit/*.lua` 登记了 101 项测试，覆盖隔离支架、候选树、审查裁决、失败与预算、交付闸门。

### 专用 Rex 服务上的端到端测试

`tests/run_e2e.lua` 的 1 项测试覆盖基础分发、合回、汇总与推回。`tests/run_gates_e2e.lua` 的 15 项测试覆盖额度、冻结、重测、真实后台守护进程、CLI 推回检查、指挥移交与回滚、无人值守闭环、唤醒与同窗清理。两者使用假模型和临时配置，在真实 Rex 服务上创建测试会话。两个入口默认在产生副作用前拒绝运行。仅在专用的独立 Rex 服务上，从当前 worktree 根目录显式开启。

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

- 旧版 v1 已完整归档于本仓库 `archive/v1-main`、`archive/v1-task-parallel` 分支及 `v1-final` Git 标签（如需查阅旧版设计或脚本，可随时通过 `git show v1-final:docs/decisions.md` 或 `git log archive/v1-task-parallel` 无损读取）。
- 暂存目录 `/Users/adrian/Documents/AntiGravity/oh-my-aiworkflow-v2` 已在正式仓验证全绿后清理移除。
