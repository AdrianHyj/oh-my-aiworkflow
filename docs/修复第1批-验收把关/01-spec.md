# 修复第1批：测试隔离、验收与交付把关 — Specification (v1，已冻结)

## 目标与背景
2026-12-30 对 `adb5529` 做了整盘检查，得到 84 条发现（F001–F084），逐条核实后没有误报。用户决定分 5 批全部修复，取舍按推荐方案。本批是第 1 批，解决三件事：
1. 测试不再碰用户正在用的 Rex，也不会启动真实模型，后面几批才能放心自动验收。
2. 没过关的结果不能当成通过，也不能自动推回。
3. 工人不再因为误判白白返工。

成功标准：下面「验收标准」逐条有离线测试，`tests/run_tests.lua` 全绿。

## 范围
| 任务 | 发现 |
|---|---|
| T1 测试隔离 | F062、F065、F064（样本部分）、F063（入口部分） |
| T2 送审与提交用同一棵树 | F021、F022、F023、F075 |
| T3 审查、裁决、终态的严格校验 | F006、F007、F068、F074 |
| T4 失败识别、范围上报、预算 | F053、F066、F067、F076 |
| T5 交付把关 | F008、F009、F018、F080、F063（推回断言部分） |
| T6 文档同步 | README、PRD、MEMORY |

## 非目标
- 第 2–5 批的其余 64 条：状态文件锁与并发、清理与目录归属、暂停与重试、额度与移交、看板显示。
- 手动或自动换模型时的轮次计数（F053 的剩余部分）放到第 4 批，与 F069 一起改。
- 原仓库工作区里另一个会话未提交的改动（`reopen`、看板高度等）。本批从 `adb5529` 开工，不包含也不处理它们。
- 不在真实 Rex 服务上跑端到端测试。

## 所有任务都必须遵守
1. 只允许这样跑测试：在自己的 worktree 根目录执行 `rex do "$PWD/tests/run_tests.lua"`。必须用 `$PWD`，写死原仓库路径会测错代码。
2. **禁止运行** `tests/run_e2e.lua`、`tests/run_gates_e2e.lua`、`install.sh`、`wf`，以及其他会创建、关闭、发送、重载的 `rex` 命令。用户的 Rex 上有真实工作在跑，README 和 MEMORY.md 里要求跑它们的说明本批不适用。
3. 如果沙箱里连不上 Rex，如实写进结果报告，不要绕过；编排器会在外面正式验收。
4. 源码和测试里不要出现行首的 Git 冲突标记，也不要出现整行只有 7 个等号的行，当前编排器会误判。测试需要这类文本时用字符串拼接生成。
5. 兼容 Lua 5.1，不引入新依赖。
6. 必须能读旧的 `state.json`：新增字段缺失时有安全默认值，已有运行目录不需要迁移。
7. 每个任务的新测试放进自己的 `tests/unit/<名称>.lua`，不依赖 Rex 会话、真实模型或网络。
8. 行为改变时同步更新受影响的既有断言，不得删除仍然有效的断言来换取通过。

## 方案要点

### T1 测试隔离
- 新建 `tests/lib/harness.lua`，提供 `test`、`assert_eq`、`assert_true`、`assert_error`、`tmpdir`、`git_repo`、`make_cfg`、`stub`（临时替换模块函数，用例结束自动还原）。
- `tmpdir` 用 `mktemp -d`，写入归属标记；清理时只删除带自己标记的目录。去掉三个测试文件里写死的 `~/.gemini/...` 路径。
- `make_cfg` 产出的配置：work_root 和 cache_root 都在临时目录；每个 profile 的 `bin` 都指向临时目录里的假程序；看板、弹窗、跳转、自动推回、通知默认全关。提供合法的计划、审查、裁决样本，字段与 `schemas/*.json` 完全一致。
- `tests/run_tests.lua` 自动加载 `tests/unit/*.lua`。每个文件返回 `function(H) ... end`。加载失败算测试失败；支持 `only=<关键字>` 按名称筛选。保留现有 15 项。
- 加一项语法检查：`lua/`、`rex/`、`tests/` 下所有 `.lua` 都能通过 `loadfile`。
- `run_e2e.lua` 和 `run_gates_e2e.lua` 开头检查环境变量 `WF_ALLOW_LIVE_REX=1`，没设就打印原因并以失败退出，且此前不得产生任何副作用。两个文件改用 `make_cfg` 的隔离配置；测试 I 和 O 不得再引用正式 `REPO_ROOT` 的模型配置。会话清理用带 attach 的 `rexc.destroy_session` 并核对结果，残留算失败。
- 产品侧保护：`handoff.ensure_daemon_alive`、`board.watch`、`daemon.run_daemon` 在 run_dir 不属于当前配置的 cache_root 时拒绝启动并说明原因。比较前解析真实路径，`/tmp` 与 `/private/tmp` 视为相同。
- `bin/wf` 增加离线测试：PATH 最前面放一个只打印参数的假 `rex`。

### T2 送审与提交用同一棵树
- 新增 `git.candidate_tree(wt_dir, base_sha, index_path)`：复制一份索引，用 `env GIT_INDEX_FILE=...` 前缀执行 `git add -A` 与 `git write-tree`，得到 tree；不改真实索引。改动文件用 `git diff --name-only -z --no-renames <base> <tree>` 按 NUL 解析；补丁用 `git -c core.quotePath=false diff --no-ext-diff --no-textconv <base> <tree>`。
- `verify.collect_diff_and_scope` 的基准由 `HEAD` 改为 `task.base_sha`（缺失时回退 `HEAD`）。工人自己提交的内容、新文件、删除、中文和带空格的文件名都要进入补丁、越界检测、锁文件检测。
- 补丁首行写明 base 和 tree。补丁超过 1 MiB 时截断，并在头部写明已截断、可到 worktree 看全文。符号链接只显示链接目标，不读取目标内容。
- 冲突标记改为只查补丁的新增行，匹配 `<<<<<<< ` 或 `>>>>>>> ` 开头；单独的 7 个等号不算。冲突文件清单也改用 `-z`。
- `handle_code_done`：验收前采一次，用于快速打回冲突标记；**验收通过后再采一次**作为送审补丁，记录 `task.reviewed_tree`。
- `finish_and_merge_task`：提交前重算候选树，与 `reviewed_tree` 不一致就回到验收和审查，不提交；同一轮最多重走一次，再不一致则停在闸门。旧 state 没有该字段时先走一次采集，不得崩溃。

### T3 审查、裁决、终态的严格校验
- `parse_review` 同时接受文本和已解析的表，两条路径走同一套校验：`verdict`、`summary`、`test_coverage_ok`、`findings` 必填且类型正确；每条 finding 的编号非空且不重复，severity 合法。不合格按现有「自动重试一次，再停闸门」处理。
- `test_coverage_ok=false` 且没有对应 finding 时，自动补一条 `major` 的测试覆盖 finding 送裁决，不得直接合回。
- `verdict=pass` 但含 `blocker` 或 `major` 时，仍按有意见送裁决。
- `parse_triage(raw, review_data)`：缺少审查数据、编号漏掉、重复、多出不存在的编号、动作不在 `fix`/`reject`/`needs_spec_change` 内、理由为空，都判为不合格。`decision` 完全由动作重算：有 `needs_spec_change` 取它，否则有 `fix` 为 `rework`，否则为 `pass`。`needs_spec_change` 缺 `spec_change_reason` 时用对应条目的理由补上。
- `util.write_json` 支持指定哪些字段空时写 `[]`、缺失时写 `null`；用于审查、裁决、计划归档和 `state.save` 里的数组字段。
- `agent.parse_output` 增加 `ok` 和 `error`：AGY 要求 `result.status` 为 `SUCCESS`；Claude 要求 `result` 且非 `is_error`；Codex 要求 `turn.completed` 或非空的输出文件。日志里有流式事件但没有成功终态时，不得拿原始日志当结果，走现有的失败重试。日志里完全没有流式事件时保留旧回退。

### T4 失败识别、范围上报、预算
- **F076** `error_signature` 不受通过数、总数、耗时、进度百分比影响。同一批失败用例得到相同签名，失败用例不同则签名不同。真实样例：`1 failed, 1571 passed in 29.08s` 与 `1 failed, 1572 passed in 30.65s` 必须相同。
- **F066** 写码结束后读取 `result-N.md`，有以 `NEEDS_SPEC_CHANGE:` 开头且内容不为空、不是「无」或 `none` 的行时：
  - 验收失败：不派下一轮，不计失败签名。按现有 `spec_change` 闸门停下，把工人的原话写进等待原因，指挥可以更新计划后用 `resolve action=unfreeze` 继续。续做时的任务简报要带上一轮的结果和测试日志路径。
  - 验收通过：照常进入审查，把这段话附进审查和裁决的提示，并记入 `warnings`。
- **F053** 时间预算只算有模型调用或测试在跑的时间，写入 `st.busy_seconds`；讨论、等人、守护进程停止的时间不计。用可注入的时钟以便测试。预算闸门的选项改为 `extend_budget` 和 `abort`；`wf resolve action=extend_budget` 每次追加一份原额度（次数和时间都加），然后继续被拦下的那一步，不退回写码。菜单同步。
- 「3 轮」的含义是一共 3 次写码，行为不变，注释写清楚。
- **F067** CR 文档的空列表写「无」，原因压成单行，文件无行尾空格；汇总写入前也去掉行尾空格。

### T5 交付把关
- 新增一个判断函数，返回「还不能交付」的原因列表，守护进程、`wf push-back`、菜单都用它。以下任一成立就不能交付：有在跑的调用；派发被冻结或指挥暂停；有任务既没完成也没跳过；没有任何任务完成；有任务被跳过且用户没接受；全量测试失败或项目配置解析失败且用户没接受；没有汇总且用户没接受；验收之后需求分支又有 `docs_dir` 以外的改动。
- **F008** 全量测试结果写入 `st.acceptance`（命令、退出码、是否超时、分支 SHA、日志路径、时间）。失败时停在 `acceptance_failed`，不生成汇总也不推回。没有配置 `test_cmd` 时不拦，但要记入 `warnings`，汇总里写明「未配置全量测试」。
- **F009** 汇总为空、写文件失败或提交失败：自动重试一次，再失败停在 `summary_failed`。「没有可提交的内容」算成功。自动推回只看 `auto_push_back_on_complete`；自动关窗只看 `auto_close_finished_workers`；两者都不再受 `auto_prompt_on_complete` 影响。旧配置里的 `force_auto_push_back` 不报错。汇总提示要告诉模型是否会自动推回，`roles/summary.md` 按实际情况给建议。
- **F080** `approved_tasks` 支持逗号分隔的字符串；为空、含未知编号、依赖没有一起批准时报错，且在 clone 之前检查。有任务被跳过时停在 `partial_delivery`；一个都没完成时停在 `nothing_delivered`，不推回。看板把完成和跳过分开显示。
- 以上闸门支持 `retry`（重跑对应步骤）、`accept`（用户接受现状并继续，记录在 state 和汇总里；`nothing_delivered` 不提供）、`abort`。通过现有机制通知 Discuss。
- **F018** `wf push-back` 不满足交付条件时拒绝并列出原因，状态、clone、原仓库都不变。已完成且已推回时重复执行仍返回成功。菜单只列出可以推回的需求。
- 一切正常时的行为不变：仍然自动汇总、自动推回、自动通报，不增加打扰。
- **F063** 测试 I 里「任务没做就推回并成功」的断言改为断言被拒绝；任务完成后再断言成功，并核对原仓库当前分支 SHA、索引和未跟踪文件内容不变。

### T6 文档
- README、PRD、MEMORY 写清：安全测试与真实端到端测试的区别和开关、新的闸门与动作、预算和轮次口径、交付条件、测试项数。文件里的命令要与实现一致。

## 放弃的备选
- 用 `git diff --check` 查冲突标记：实测会把合法标题线也报成冲突。
- 全量测试失败仍推回、只在通报里标注：用户可能直接合并，风险大于多问一次。
- 验收产物自动删除：可能误删工人成果，改为进补丁由审查判断。

## 边界与错误处理
- 所有新闸门都要能从 state 恢复：守护进程重启后不丢失、不重复通知、不重复推回。
- 读不到 `result-N.md`、审查文件或项目配置时，给出明确原因，不当成「没有问题」。
- 任何拒绝都不得改动用户的原仓库。

## 验收标准
1. 不设 `WF_ALLOW_LIVE_REX` 时，两个端到端文件立即失败退出，没有副作用。
2. 同时创建两个测试目录互不影响；没有标记的目录拒绝删除。
3. cache_root 之外的 run_dir 无法启动守护进程，也没有拉起任何进程。
4. 工人自行提交的内容、验收产生的文件、中文名文件都出现在送审补丁里；审后再改一个字节，不会被提交。
5. 含 7 个等号标题线的文件能通过；真实冲突块被拦下。
6. 审查缺字段、覆盖为假、裁决漏项或重复，都不能合回；空 `findings` 归档为 `[]`。
7. 只有通过数不同的两次失败，第 2 次就停下。
8. 工人上报 `NEEDS_SPEC_CHANGE` 且验收失败时，不再派下一轮。
9. 创建时间早于 5.5 小时但实际运行很短的需求仍能派发；超限后追加预算可以继续。
10. 全量测试失败、汇总失败、有跳过、全部跳过，四种情况都不自动推回；`accept` 后可以继续（全部跳过除外）。
11. 任务没做完时 `wf push-back` 被拒绝，原仓库没有新分支。
12. 正常路径仍然全自动推回并完成。

## 涉及文件与风险
- 核心：`lua/daemon.lua`、`lua/main.lua`、`lua/verify.lua`、`lua/git.lua`、`lua/util.lua`、`lua/agent.lua`、`lua/state.lua`、`lua/dag.lua`、`lua/handoff.lua`、`lua/board.lua`、`rex/init.lua`、`roles/`、`config/models.toml`、`tests/`。
- 不涉及锁文件和外部依赖。
- `daemon.lua` 几乎每个任务都要改，T2 到 T5 会串行执行。
- 与另一个会话未提交的改动在 `main.lua`、`board.lua`、`state.lua`、`rex/init.lua`、`tests/` 上有重叠，合并到 `main` 时需要处理冲突。
- 两个端到端文件本批只做语法检查，不实际运行，合并前要在独立 Rex 服务上补跑。

## 环境与测试命令
- `base_branch`：`main`（`adb5529`）
- `setup_cmd`：无
- `test_cmd`：`export PATH=$HOME/.local/bin:$PATH && rex do $PWD/tests/run_tests.lua && sh -n bin/wf && sh -n bin/wf-wrap`
- 核实依据：`~/.aiworkflow/oh-my-aiworkflow/检查工作流/verify/group1.md` 至 `group4.md`，以及同目录 `offline-harness/` 里的离线复现脚本，可只读参考。
