# 最终验收汇总报告：`oh-my-aiworkflow/修复第1批-验收把关`

## 1. 需求概述与变更范围

- **运行标识（`run_id`）**：`oh-my-aiworkflow/修复第1批-验收把关`
- **交付状态**：**全量完成（6 / 6 任务全部 `done`，0 跳过，0 强行放行异常）**
- **关联规格（Spec，v1 已冻结）**：[01-spec.md](file:///Users/adrian/aiw/oh-my-aiworkflow/修复第1批-验收把关/docs/修复第1批-验收把关/01-spec.md)
- **拆解计划（Plan）**：[02-plan.json](file:///Users/adrian/aiw/oh-my-aiworkflow/修复第1批-验收把关/docs/修复第1批-验收把关/02-plan.json)
- **运行状态文件（State）**：[state.json](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/state.json)
- **CR 变更单（`changes`）**：**无**（`state.json` 中 `changes: {}`，全程未发生需求或计划 CR 修订）
- **本地原仓库（`origin_repo`）**：`/Users/adrian/Documents/oh-my-aiworkflow`（基线分支 `main` @ `adb5529`）
- **隔离 Clone 路径（`clone_dir`）**：`/Users/adrian/aiw/oh-my-aiworkflow/修复第1批-验收把关`
- **需求分支（`branch`）**：`aiw/修复第1批-验收把关`

### 批次目标与覆盖范围
本需求为 `adb5529` 全盘审计 84 条发现（F001–F084）5 批修复计划中的**第 1 批**，共覆盖 **20 条审计发现**（`F006`、`F007`、`F008`、`F009`、`F018`、`F021`、`F022`、`F023`、`F053`、`F062`、`F063`、`F064`、`F065`、`F066`、`F067`、`F068`、`F074`、`F075`、`F076`、`F080`）及三份核心文档同步，解决三项核心问题：
1. **测试隔离（T1）**：建立离线测试支架 `tests/lib/harness.lua` 与 `tests/unit/*.lua` 自动加载体系，为 `run_e2e.lua` / `run_gates_e2e.lua` 增加无副作用前置守卫 `WF_ALLOW_LIVE_REX=1`，并在 `handoff`、`board`、`daemon` 入口拒绝 `cache_root` 之外的 `run_dir`，确保测试绝不触碰用户正在使用的 Rex 会话与真实模型。
2. **候选树一致性、审查裁决契约与交付把关（T2、T3、T5）**：通过临时索引采集候选树 `git.candidate_tree` 保证送审补丁与最终提交树一致（`reviewed_tree`）；统一并收紧审查、裁决与三家 CLI（AGY / Claude / Codex）流式成功终态校验及 JSON 保形归档；新增统一交付把关模块 `lua/delivery.lua`，覆盖全量验收记录 `st.acceptance`、汇总双写与分支对象核验、`partial_delivery` / `nothing_delivered` / `acceptance_failed` / `summary_failed` / `delivery_blocked` 闸门及预推回持久化防重机制。
3. **失败签名归一化、范围上报与活跃时间预算（T4）及文档同步（T6）**：消除通过数与耗时对 `error_signature` 熔断的干扰，支持工人 `NEEDS_SPEC_CHANGE:` 冻结上报，将运行时间预算改为仅统计模型/测试实际活跃区间并集（`st.busy_seconds`）且支持 `extend_budget` 原地续跑；同步更新 `README.md`、`docs/PRD.md`、`docs/MEMORY.md`。

### Commit 列表（`adb5529..HEAD`，共 7 个提交，32 个文件变更，+20,252 / -1,032 行）

| 序号 | 短 SHA | 完整提交 SHA-256 | 提交时间 | 提交说明 | 变更统计 |
|---|---|---|---|---|---|
| 1 | `b99697e` | `b99697e7c9d7eb055764578ed2ff68502910737c4f5bb4c8284f434faa23ab14` | `2026-12-30 20:58:46 -0800` | `docs: freeze spec and plan` | 2 files, +329 |
| 2 | `23384d0` | `23384d0f0c54dd5bde55ee5c9efddb16ccd060a68591fcff1ac4ecf88737f774` | `2026-12-30 23:31:12 -0800` | `T1: 测试隔离：统一支架、单元测试目录与真实 Rex 开关` | 9 files, +4,821 / -410 |
| 3 | `72f1c7a` | `72f1c7a6e5948edfcfceba85b418f8c8bfc01c31b6b441dda30f18dd2cbabc4d` | `2026-12-31 00:17:36 -0800` | `T2: 送审补丁与提交内容使用同一棵候选树` | 4 files, +996 / -89 |
| 4 | `a19b794` | `a19b79466c38f9cfd4c018252b86fb44ce09cc471afa0e78138557f9a5259011` | `2026-12-31 00:58:54 -0800` | `T3: 审查、裁决与模型终态的严格校验` | 10 files, +1,739 / -96 |
| 5 | `44c8b33` | `44c8b33cd85406823009d00ba38e97786dfbcf055c21917ad40efbff97d1f7a4` | `2026-12-31 07:05:34 -0800` | `T4: 失败识别、范围上报与运行预算` | 11 files, +5,412 / -143 |
| 6 | `a8eed81` | `a8eed81b5cc6d13c664523e5cfb8fbfa51b639686561b56da27be9e26515e235` | `2026-12-31 09:48:54 -0800` | `T5: 交付把关：没过关就不自动推回` | 16 files, +6,805 / -228 |
| 7 | `0701a18` | `0701a18a0866480c3854b4215cde4efb0017332b8c047ced2ec9ccba6aa7fbd6` | `2026-12-31 12:51:44 -0800` | `T6: 同步 README、PRD 与 MEMORY` | 3 files, +116 / -32 |

---

## 2. 任务完成矩阵

### 运行级模型覆盖（Run-Level Overrides）
- `2026-12-31T05:13:50Z` 指挥（`claude_opus`）触发额度暂停后，于 `05:32:47Z` 交接切换至 `agy_carbon`，并设置运行级 `state.overrides`：
  - `discuss`: `agy_carbon`（`agy/gemini-4-carbon-high`）
  - `plan`: `agy_carbon`（`agy/gemini-4-carbon-high`）
  - `triage`: `agy_carbon`（`agy/gemini-4-carbon-high`）
  - `summary`: `agy_carbon`（`agy/gemini-4-carbon-high`）
- 各子任务的单任务 `task.override` 与计划指定 `profile` 均为 `null`（未发生单任务级模型覆盖）。

### 子任务执行与合回矩阵

| 任务 | 标题 | 依赖 | 复杂度 | 实际执行模型与 Override / Fallback 历史（核对 `run_history` & `live-feed.log`） | 轮次 | 合回状态 | `merged_sha` |
|---|---|---|---|---|---|---|---|
| **T1** | 测试隔离：统一支架、单元测试目录与真实 Rex 开关 | 无 | `complex` | **写码（`code_complex`）**：`agy_neon`（`agy/gemini-4-neon-high`）<br>**审查（`review`）**：默认 `codex_astra`（`codex/gpt-6.3-astra`，r1–r3 前序通过）；r3 末次送审 `codex_astra` `exit=1` 后触发 `quota_fallback` 切换至 `agy_carbon`（`agy/gemini-4-carbon-high`）完成终审<br>**裁决（`triage`）**：r1 交接前使用 `claude_opus`（`claude/claude-opus-5-6`）；r2–r3 按运行级 `override` 使用 `agy_carbon`（`agy/gemini-4-carbon-high`，r2 曾发生 2 次瞬时 `exit=1` 后重试成功） | 3 | `done` | `23384d0`（`23384d0f0c54dd5bde55ee5c9efddb16ccd060a68591fcff1ac4ecf88737f774`） |
| **T2** | 送审补丁与提交内容使用同一棵候选树 | `T1` | `complex` | **写码（`code_complex`）**：`agy_neon`（`agy/gemini-4-neon-high`，r1/r2 初次拉起曾遇 2 次瞬时 `exit=1` 触发重复签名停顿，重排后 r2 写码一次通过）<br>**审查（`review`）**：默认 `codex_astra`（`codex/gpt-6.3-astra`）`exit=1` 后触发 `quota_fallback` 切换至 `agy_carbon`（`agy/gemini-4-carbon-high`）完成终审（0 findings 直接合回）<br>**裁决（`triage`）**：未触发 | 2 | `done` | `72f1c7a`（`72f1c7a6e5948edfcfceba85b418f8c8bfc01c31b6b441dda30f18dd2cbabc4d`） |
| **T3** | 审查、裁决与模型终态的严格校验 | `T1` | `complex` | **写码（`code_complex`）**：`agy_neon`（`agy/gemini-4-neon-high`，r1 成功；r2/r3 初次拉起遇 2 次瞬时 `exit=1`，重排后 r3 成功）<br>**审查（`review`）**：r1 初次 `agy_carbon` 2 次瞬时 `exit=1`，重排后 `codex_astra` `exit=1` 触发 `quota_fallback` → `agy_carbon` 完成 r1 审查；r3 同样由 `codex_astra` `exit=1` 触发 `quota_fallback` → `agy_carbon`（`agy/gemini-4-carbon-high`）终审通过（0 findings）<br>**裁决（`triage`）**：运行级 `override` `agy_carbon`（`agy/gemini-4-carbon-high`，r1 `rework`；r3 免裁决） | 3 | `done` | `a19b794`（`a19b79466c38f9cfd4c018252b86fb44ce09cc471afa0e78138557f9a5259011`） |
| **T4** | 失败识别、范围上报与运行预算 | `T1` | `complex` | **写码（`code_complex`）**：`agy_neon`（`agy/gemini-4-neon-high`，r1 成功；r2/r3 经历瞬时启动失败与 r3 多轮审查返工收敛后完成）<br>**审查（`review`）**：r1 前三次尝试 `codex_astra` 触发 `quota_fallback` → `agy_carbon` 均遇瞬时 `exit=1`，第四次恢复为默认 `codex_astra`（`codex/gpt-6.3-astra`）并完成 r1 及 r3 全部 6 次正式审查<br>**裁决（`triage`）**：运行级 `override` `agy_carbon`（`agy/gemini-4-carbon-high`；r3 末次遇到瞬时 `exit=1` 后经 `triage_resumed` 原地恢复裁决 `pass`） | 3 | `done` | `44c8b33`（`44c8b33cd85406823009d00ba38e97786dfbcf055c21917ad40efbff97d1f7a4`） |
| **T5** | 交付把关：没过关就不自动推回 | `T3`, `T4` | `complex` | **写码（`code_complex`）**：`agy_neon`（`agy/gemini-4-neon-high`，r1、r2、r3 均使用默认模型，r3 经历 CLI 瞬时 `exit=1` 重试与两轮返工收敛后完成，无 fallback）<br>**审查（`review`）**：全程默认 `codex_astra`（`codex/gpt-6.3-astra`，完成 r1、r2 及 r3 三次审查，无 fallback）<br>**裁决（`triage`）**：运行级 `override` `agy_carbon`（`agy/gemini-4-carbon-high`，完成 r1 `rework`、r2 `rework` 及 r3 终审 `pass`） | 3 | `done` | `a8eed81`（`a8eed81b5cc6d13c664523e5cfb8fbfa51b639686561b56da27be9e26515e235`） |
| **T6** | 同步 README、PRD 与 MEMORY | `T2`, `T5` | `simple` | **写码（`code_simple`）**：`codex_sol`（`codex/gpt-6.2-sol`，r1 一次通过，无 override/fallback）<br>**审查（`review`）**：`codex_astra`（`codex/gpt-6.3-astra`，r1 一次完成 `verdict=pass`，无 fallback）<br>**裁决（`triage`）**：运行级 `override` `agy_carbon`（`agy/gemini-4-carbon-high`；初次遇到 2 次瞬时 `exit=1`，经 `triage_resumed` 直接恢复裁决 `pass`） | 1 | `done` | `0701a18`（`0701a18a0866480c3854b4215cde4efb0017332b8c047ced2ec9ccba6aa7fbd6`） |

---

## 3. 验证证据

### 3.1 各任务验收命令与测试日志

> 说明：6 个任务按拓扑依赖串行执行并合回，每个任务合回时 `base_sha` 均等于需求分支当前 `HEAD`，均通过 Fast-Forward 无冲突合回，因此未产生变基复测日志 `merge-test-N.log`。

| 任务 | `accept_cmd` | 任务测试日志与结果 | 独立审查与裁决归档 |
|---|---|---|---|
| **T1** | `export PATH="$HOME/.local/bin:$PATH" && test -s tests/unit/harness_selftest.lua && rex do "$PWD/tests/run_tests.lua" && sh -n bin/wf && sh -n bin/wf-wrap` | [test-1.log](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T1/test-1.log)（24/24）<br>[test-2.log](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T1/test-2.log)（25/25）<br>[test-3.log](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T1/test-3.log)（**25 passed, 0 failed**） | r1：9 项 `fix` → 返工<br>r2：6 项 `fix` → 返工<br>r3（收敛后终审）：[review-3.json](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T1/review-3.json) **`verdict=pass`（0 findings，`test_coverage_ok=true`）** |
| **T2** | `export PATH="$HOME/.local/bin:$PATH" && test -s tests/unit/candidate_tree.lua && rex do "$PWD/tests/run_tests.lua" && sh -n bin/wf && sh -n bin/wf-wrap` | [test-2.log](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T2/test-2.log)（**34 passed, 0 failed**） | r2：[review-2.json](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T2/review-2.json) **`verdict=pass`（0 findings，`test_coverage_ok=true`）** |
| **T3** | `export PATH="$HOME/.local/bin:$PATH" && test -s tests/unit/review_contract.lua && rex do "$PWD/tests/run_tests.lua" && sh -n bin/wf && sh -n bin/wf-wrap` | [test-1.log](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T3/test-1.log)（42/42）<br>[test-3.log](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T3/test-3.log)（**42 passed, 0 failed**） | r1：3 项 `fix`（[triage-1.json](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T3/triage-1.json)）→ 返工<br>r3：[review-3.json](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T3/review-3.json) **`verdict=pass`（0 findings，`test_coverage_ok=true`）** |
| **T4** | `export PATH="$HOME/.local/bin:$PATH" && test -s tests/unit/failure_budget.lua && rex do "$PWD/tests/run_tests.lua" && sh -n bin/wf && sh -n bin/wf-wrap` | [test-1.log](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T4/test-1.log)（50/50）<br>[test-3.log](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T4/test-3.log)（**76 passed, 0 failed**） | r1：5 项 `fix`（[triage-1.json](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T4/triage-1.json)）→ 返工；r3 前序多轮修复契约版本、`summary` 预算回退、`task.md` 重刷、依赖恢复与 `cp -p` 后，末次 [review-3.json](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T4/review-3.json)（`test_coverage_ok=true`，5 findings）经 [triage-3.json](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T4/triage-3.json) 裁决 **`decision=pass`（5 `reject`）** |
| **T5** | `export PATH="$HOME/.local/bin:$PATH" && test -s tests/unit/delivery_gate.lua && rex do "$PWD/tests/run_tests.lua" && sh -n bin/wf && sh -n bin/wf-wrap` | [test-1.log](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T5/test-1.log)（87/87）<br>[test-2.log](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T5/test-2.log)（94/94）<br>[test-3.log](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T5/test-3.log)（**117 passed, 0 failed**） | r1：8 项 `fix`（[triage-1.json](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T5/triage-1.json)）→ 返工<br>r2：10 项 `fix`（[triage-2.json](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T5/triage-2.json)）→ 返工<br>r3 前序再修 8 项 `fix` 后，末次 [review-3.json](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T5/review-3.json)（7 findings）经 [triage-3.json](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T5/triage-3.json) 裁决 **`decision=pass`（7 `reject`）** |
| **T6** | `export PATH="$HOME/.local/bin:$PATH" && grep -q WF_ALLOW_LIVE_REX README.md && grep -q acceptance_failed docs/PRD.md && grep -q extend_budget docs/PRD.md && ! grep -nE "rex do /Users/[^ ]*/tests/" README.md docs/PRD.md docs/MEMORY.md && rex do "$PWD/tests/run_tests.lua"` | [test-1.log](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T6/test-1.log)（**117 passed, 0 failed**） | r1：[review-1.json](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T6/review-1.json) **`verdict=pass`**（`test_coverage_ok=true`，2 条 `minor`），经 [triage-1.json](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T6/triage-1.json) 裁决 **`decision=pass`（2 `reject`）** |

### 3.2 全量验收测试（`acceptance-test.log`）

- **项目配置文件**：[project.toml](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/project.toml)
- **执行命令（`test_cmd`）**：
  ```sh
  export PATH=$HOME/.local/bin:$PATH && rex do $PWD/tests/run_tests.lua && sh -n bin/wf && sh -n bin/wf-wrap
  ```
- **全量验收日志**：[acceptance-test.log](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/acceptance-test.log)
- **执行结果**：**`SUMMARY: 117 passed, 0 failed`**（`{"failed":0,"passed":117,"skipped":0}`，退出码 `0`）
  - 原有核心单元测试：15 项全绿
  - 全仓 `lua/`、`rex/`、`tests/` `.lua` `loadfile` 语法检查：1 项全绿
  - T1 `tests/unit/harness_selftest.lua`：9 项全绿
  - T2 `tests/unit/candidate_tree.lua`：9 项全绿
  - T3 `tests/unit/review_contract.lua`：8 项全绿
  - T4 `tests/unit/failure_budget.lua`：34 项全绿
  - T5 `tests/unit/delivery_gate.lua`：41 项全绿
  - Shell 包装脚本语法校验：`sh -n bin/wf` 与 `sh -n bin/wf-wrap` 均通过

### 3.3 独立审查摘要
全流程 6 个任务累计经过多轮跨模型零记忆独立审查与裁决：
- **T1–T3** 在返工修复所有审查指出的路径逃逸、会话归属保护、硬链接污染、测试覆盖合成判定、`state.json` 空数组保形路径与单对象 CLI 封套识别问题后，均取得独立审查 **`verdict=pass` 且 `findings=[]`**。
- **T4** 累计修复第 1 轮 5 项与第 3 轮前序 5 项审查问题（含失败用例 ID 保真排序、含空格参数化通过行过滤、预算恢复中断防丢阶段、`meta.ended_at` 活跃时间截断、同轮 `result-N.md` 隔离、`contract_version` 过期结果拦截、`summary` 预算暂停 CR 回退、`task.md` 重刷、前置依赖就绪检查及 `cp -p` racy-git 修复），最终 76 项离线测试全绿。
- **T5** 累计修复第 1 轮 8 项、第 2 轮 10 项及第 3 轮前序 8 项审查问题（含验收基线 SHA 强校验、检出分支与非 `docs_dir` 脏工作树拦截、按提交范围 `acc_sha..cur_sha` 扫描非文档提交、目标提交 `03-summary.md` 普通文件与审计披露校验、`pending_push_sha` + `pending_push_owner` 崩溃防重与失效接管、预推回与归档前并发 `abort`/冻结条件保存保护、离线 `rex.exec.start` 硬件级防漏桩保护等），最终 41 项专项测试、全仓 117 项测试全绿。
- **T6** 第 1 轮即获独立审查 **`verdict=pass`**（`test_coverage_ok=true`），两处细微文档措辞建议经裁决核实后备案放行。

---

## 4. 未采纳的审查意见（Rejected Findings）

核对 `state.json` 中全部 `tasks.*.rejected_findings` 及磁盘上全部 10 份 `triage-*.json`：
- **T1、T2、T3** 以及 **T4 第 1 轮、T5 第 1–2 轮** 均无任何 `reject` 条目（所有发现均裁决为 `fix` 并已完成代码修复与测试验证）。
- 全运行共有 **14 条** `reject` 条目（**T4 第 3 轮 5 条、T5 第 3 轮 7 条、T6 第 1 轮 2 条**），完整清单、对应轮次、原审查意见与裁决理由如下，供人类逐条复核：

### 4.1 任务 T4（Round 3，共 5 条）
来源：[tasks/T4/review-3.json](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T4/review-3.json) / [tasks/T4/triage-3.json](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T4/triage-3.json)

1. **`[T4 / Round 3] F1`（原审查级别：`blocker`，位置：`lua/main.lua:196-207；lua/daemon.lua:1524-1558、1807-1808、1975-1994`）**
   - **原审查意见**：计划修订新增未完成任务时，只清除了等待预算的汇总参数，没有撤销已经派发的汇总。若追加预算恢复汇总后再通过 CR 新增 T2，`stage` 会回到 `working`，但旧 `summary` 调用仍在 `active_runs` 中；该调用完成时直接进入 `handle_summary_done`，默认配置下可能提交汇总、推回分支并将需求标记为 `done`。
   - **裁决理由（`reject`）**：属于下游任务 T5「交付把关」的明确职责及第 2–5 批范围（F011/F018），并非 T4（F053/F066/F067/F076）规格要求或引入的回归。核查 01-spec.md 第 74–75 行「T5 交付把关」明确规定由 T5 新增统一交付判断函数，在存在「有在跑的调用；派发被冻结或指挥暂停；有任务既没完成也没跳过」任一情况时阻止交付与推回（02-plan.json 第 140–176 行亦明确 T5 depends_on: ["T3", "T4"] 且 owns 含 lua/delivery.lua、lua/daemon.lua、lua/main.lua）；同时汇总运行期间提交 CR 的在途拦截对应审计发现 F011（findings-snapshot.md 第 61–63 行），归入 01-spec.md 第 21 行「非目标：第 2–5 批的其余 64 条」。基线 adb5529 的 handle_summary_done 本就不含该检查，T4 已在职责内处理汇总预算暂停态回退（lua/main.lua:196-207、lua/daemon.lua:1978-1982），不应在 T4 提前抢写 T5 的交付把关逻辑以免与 lua/delivery.lua 冲突。（注：下游 T5 随后已在 `lua/delivery.lua` 与 `lua/daemon.lua` 中实装交付前 `dag.all_done` 及控制态校验。）

2. **`[T4 / Round 3] F2`（原审查级别：`major`，位置：`lua/daemon.lua:1170-1209`）**
   - **原审查意见**：同步验收结束后，只有通过分支会重新加载控制状态并检查 `start_cv`。若旧 `accept_cmd` 执行期间计划已将其改为可通过的新命令，旧命令返回失败后仍会记录失败签名、触发熔断或派发下一轮写码。
   - **裁决理由（`reject`）**：属于 01-spec.md 第 21 行明确排除的「非目标：第 2–5 批的其余 64 条：状态文件锁与并发、…、暂停与重试」（对应审计发现 F002、F012、F058），超出 T4 冻结规格（F053/F066/F067/F076）且未破坏既有行为。在 T4 正常流程中，F066（spec_change 闸门）与 F053（budget 闸门）均在同步 accept_cmd 未运行或已结束后才停在 waiting 等待指挥修订计划并执行 unfreeze/extend_budget；而守护进程同步阻塞于 verify.run_shell_check（lua/daemon.lua:1170）期间由外部进程并发热改磁盘 02-plan.json/state.json 属于 F002（「长测试期间热更新计划」，group1.md 第 40 行）与 F012（「正在写码、测试…的任务不允许改定义」，group1.md 第 148 行）的跨进程并发竞态问题，按已冻结 Spec 留待后续批次统一通过状态锁与事务合并解决。

3. **`[T4 / Round 3] F3`（原审查级别：`major`，位置：`lua/daemon.lua:458-484、2009-2046；tests/unit/failure_budget.lua:3279-3289、3349-3355`）**
   - **原审查意见**：预算暂停期间新增前置依赖后，恢复逻辑只检查依赖的 `done` 状态，仍在暂停前创建的旧 worktree 上写码或重验，前置任务合入需求分支的新文件和修改不会自动出现在该 worktree 中。
   - **裁决理由（`reject`）**：属于 01-spec.md 第 21 行「非目标：第 2–5 批（状态文件锁与并发、…、暂停与重试）」（对应 F012/F020/F025），超出 T4 冻结规格（F053/F066/F067/F076）与 owns 边界（02-plan.json 中 T4 不拥有 lua/git.lua 或 lua/dag.lua）。按本仓既有架构（roles/code.md 规则 3 与 lua/git.lua:555-618 prepare_merge），写码工作树在合回前始终基于 task.base_sha 保留未提交改动，全仓从不在任务中途对含未提交改动的脏工作树自动执行 stash/rebase（在未实装第 2–5 批 F020 备份引用校验前擅自自动变基脏工作树反而有丢失工人未提交代码的风险）。T4 已保证恢复前等待新增前置依赖完成且不死锁前置调度（lua/daemon.lua:458-513, 2117-2135），后续进入 finish_and_merge_task 时 git.prepare_merge 会检测 cur_demand ~= task.base_sha 并强制变基及执行 merge_cmd 合回复测，不会绕过分支推进门禁。

4. **`[T4 / Round 3] F4`（原审查级别：`major`，位置：`lua/daemon.lua:623-625、687-690、1631；lua/agent.lua:434-438、504-511`）**
   - **原审查意见**：同轮重验会再次派发 `review` 或 `triage`，但输出文件仍复用 `out-<role>-r<round>.txt`，派发前只删除了 `meta` 文件；若上一份审查输出是 `pass`，新调用正常退出却未生成新输出文件，Codex 解析器会优先读取旧文件。
   - **裁决理由（`reject`）**：该问题即既有审计发现 F033（「同轮重试复用输出，可能吃到上次裁决」，findings-snapshot.md 第 176–179 行、group1.md 第 229–240 行）及 F070，属于 01-spec.md 第 21 行明确排除的「非目标：第 2–5 批的其余 64 条（…暂停与重试）」，并非 T4 引入的问题。out-\<role\>-r\<round\>.txt 的命名与 agent.parse_output 读取优先级自基线 adb5529 起即如此（T2 同轮 tree_mismatch 重验与 T3 同轮 transient_retry 亦沿用同一机制），且按 group1.md 第 237 行核实结论，修改输出文件命名与生命周期需联动修改 lua/agent.lua、lua/board.lua:232-233 与 tests/run_e2e.lua:180-181（均不在 T4 owns 内），应按总体规划留在第 2–5 批统一治理。

5. **`[T4 / Round 3] F5`（原审查级别：`minor`，位置：`lua/git.lua:286-290`）**
   - **原审查意见**：本轮将候选索引复制改为 `cp -p`，属于 `owns` 之外的生产代码修改，且补丁未包含稳定复现跨秒索引时间问题的独立回归用例。
   - **裁决理由（`reject`）**：合理的良性越界（scope_drift），符合 roles/triage.md 规则 2，予以放行并完整记入最终验收报告（03-summary.md）供人类复核。核实 lua/git.lua:286-290 仅将 git.candidate_tree 复制临时索引的 cp -- 改为 cp -p -- 以保留原 .git/index 的 mtime：当 tests/unit/candidate_tree.lua 第 258–267 行在同一整秒 T 内提交「旧值\n」（7 字节）并就地改写为等长「新值\n」（7 字节），而 candidate_tree 跨秒在 T+1 复制索引时，不带 -p 会令临时索引获得 mtime = T+1 > ce.mtime(T)，导致 Apple Git 的 racy-git 机制跳过重哈希而漏检修改文件，既造成 T4 全量测试门禁 rex do "$PWD/tests/run_tests.lua" 偶发失败，也是 01-spec.md T2/F023 候选树采集的真实缺陷。cp -p 为最小 POSIX 安全修复，不改动真实 .git/index（test-3.log 76/76 全绿），result-3.md 已完整记录根因与 10/10 压测证据；若打回还原反而会恢复全量门禁偶发失败与候选树漏检缺陷。

### 4.2 任务 T5（Round 3，共 7 条）
来源：[tasks/T5/review-3.json](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T5/review-3.json) / [tasks/T5/triage-3.json](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T5/triage-3.json)

6. **`[T5 / Round 3] T5-R3-01`（原审查级别：`major`，位置：`rex/init.lua:551-577,855-870；lua/main.lua:1377-1451`）**
   - **原审查意见**：交付闸门的确认请求只携带 `action=accept`，没有绑定用户看到的闸门标识；若打开 `partial_delivery` 弹窗后另一入口先接受部分交付、随后全量测试失败，旧弹窗上的确认会被解释为接受 `acceptance_failed`。
   - **裁决理由（`reject`）**：属于已冻结 01-spec.md「非目标」中明确延后至第 2–5 批的 F038（闸门持久化身份 gate_id 与跨入口动作版本绑定）。01-spec.md「范围」限定 T5 仅处理 F008、F009、F018、F080、F063（推回断言部分），并在「非目标」明确排除其余 64 条（含状态文件锁与并发、暂停与重试中的 F038）。当前 rex/init.lua:551-577,855-870 与 lua/main.lua:435,1377-1451 的 wf resolve action=accept 接口同既有 retry/skip/unfreeze/extend_budget/abort 完全一致，且服务端已校验 waiting_human、拒绝 nothing_delivered 与 branch_error 并按闸门类型校验基线 SHA；完整的 gate_id 协议应在第 2–5 批 F038 统一设计实现，避免本批局部引入不兼容字段。

7. **`[T5 / Round 3] T5-R3-02`（原审查级别：`major`，位置：`lua/main.lua:262-264,1377-1451；lua/state.lua:535-543`）**
   - **原审查意见**：`accept` 读取状态后还会执行 Git 查询，最终通过无条件 `save_control` 写回整份旧快照；若期间另一入口已经执行 `abort` 或 CR 冻结，`is_control` 分支只递增 `control_seq`，仍会覆盖新状态。
   - **裁决理由（`reject`）**：属于已冻结 01-spec.md「非目标」首项明确延后至第 2–5 批的 F002（控制命令读改写串行落盘与并发事务，即 group1.md 中规划的 state.update 统一改造）。当前 lua/main.lua 中全部控制分支（retry、accept、escalate、skip、unfreeze、extend_budget、pause_conductor、abort 等）统一使用 save_control(rdir, st)，而 T5 已在守护进程交付收敛（lua/daemon.lua:1749-1820,2005-2046,2307-2378）与手动 wf push-back（lua/main.lua:1734-1790,1846-1885）的推回副作用边界实现持锁条件保存与终态/冻结复核；全控制面命令的统一锁内事务更新属于第 2–5 批 F001/F002 范围。

8. **`[T5 / Round 3] T5-R3-03`（原审查级别：`major`，位置：`lua/daemon.lua:2251-2253,2330-2349；lua/util.lua:303-316`）**
   - **原审查意见**：汇总写入前只检查检出分支，未验证 `docs_dir` 的实际目录归属；若 clone 中的 `docs_dir` 或其父目录被替换为指向原仓库的符号链接，`atomic_write` 会沿链接在原仓库写入 `03-summary.md`。
   - **裁决理由（`reject`）**：属于已冻结 01-spec.md「非目标」明确延后至第 2–5 批的 F081（清理与目录归属：docs_dir 路径逃逸或仓库内目录级符号链接导致冻结文档/汇总在 git add 失败前经 atomic_write 写到 clone 外，见 findings-snapshot.md F081）。T5 范围内的 F009 要求校验汇总非空、双写返回值、Git 提交成功及目标提交中 03-summary.md 有效（lua/daemon.lua:2330-2361 已校验检出分支、双写与提交结果，lua/git.lua show_file_at_ref 已拒绝 120000 符号链接对象）；跨 config.lua、main.lua（approve-plan/unfreeze）、util.lua 与 daemon.lua 的 docs_dir 目录句柄/禁软链写入属于第 2–5 批 F081 统一治理范围。

9. **`[T5 / Round 3] T5-R3-04`（原审查级别：`major`，位置：`lua/git.lua:833-869`）**
   - **原审查意见**：将本地绝对路径直接传给 `git push` 仍会应用 Git 的 `url.*.insteadOf` 和 `url.*.pushInsteadOf` 配置；存在 URL 改写时，提交可能发送到其他仓库，事后核对原仓库 SHA 报错无法撤销。
   - **裁决理由（`reject`）**：超出已冻结 01-spec.md 本批范围（推回目的地与传输约束属于第 2–5 批 F017）。当前 lua/git.lua:833-869 已拒绝选项前缀与 URL scheme，解析 st.origin_repo 规范本地路径并校验 --git-dir、原仓库检出分支及源提交 40/64 位固定 SHA，直接执行 git push -- \<canon_origin\> \<target_sha\>:refs/heads/\<demand_branch\> 绕过被篡改的 remote.origin.url / pushurl（tests/unit/delivery_gate.lua 第 32 项已验证），并在推回后强制核对原仓库目标引用 SHA。针对用户全局/仓库级 url.*.pushInsteadOf 改写本地绝对文件系统路径的协议限制属于第 2–5 批 F017 深度加固范畴，非 T5 缺陷。

10. **`[T5 / Round 3] T5-R3-05`（原审查级别：`major`，位置：`lua/delivery.lua:743-757；lua/main.lua:1846-1885,1898-1910,1928-1938；lua/git.lua:850-853`）**
    - **原审查意见**：原仓库已检出目标分支时，共享判断仍认为可以推回；手动推回先保存预约，再由 Git 层拒绝并释放预约保存一次，导致 `control_seq` 至少增加两次，违反 F018 拒绝时 `state.json` 不变的要求。
    - **裁决理由（`reject`）**：混淆了 01-spec.md 定义的「需求交付条件（delivery.check）」与「原仓库 Git 推回目标分支检出保护（F017）」，且所提改法会破坏人工推回正常流程。01-spec.md「T5 交付把关」第 72 行明确枚举了共享判断函数的 8 类交付阻断条件，第 80 行（F018）规定「wf push-back 不满足交付条件时拒绝并列出原因，状态、clone、原仓库都不变」——所有不满足 delivery.check 的拒绝路径在 lua/main.lua:1816-1819 均未写入 state.json（测试第 7、28、37b、40 项已逐字节验证）。而当全部交付条件均已满足时，先落盘 pending_push_sha 预约并在 Git 推回因原仓库检出同名分支失败后释放预约，是防崩溃重复推回的正常事务记录，期间 stage、clone 与原仓库均未改变；反之若按建议将「原仓库已检出目标分支」塞入共享 delivery.check，会导致 lua/daemon.lua:1964-1972 的 finalize_delivery（即使 auto_push_back_on_complete=false）也误入 delivery_blocked 闸门，其 retry（lua/main.lua:1349-1359）会清空已通过的 st.acceptance 与已生成的 03-summary.md 并强制重跑全量测试和汇总模型。

11. **`[T5 / Round 3] T5-R3-06`（原审查级别：`major`，位置：`lua/daemon.lua:1865-1905；lua/main.lua:1803-1814,1865-1872；lua/git.lua:48-60`）**
    - **原审查意见**：恢复 `pending_push_sha` 时将原仓库引用查询失败与目标分支确实不存在视为同一情况；若上次推回已落地但重启期间原仓库暂时不可读且旧执行者已退出，恢复逻辑可能释放预约并再次执行推回。
    - **裁决理由（`reject`）**：所指为极端双重故障边界（git push 已落地后状态保存前进程崩溃，且重启恢复瞬间本机原仓库目录恰好暂时不可读、旧 PID 又已退出），其中「区分外部查询异常与不存在」属于第 2–5 批故障模型（如 F010/F042/F073/F079），且当前实现不会产生实质破坏：若原仓库持续不可读，lua/git.lua:839-842 在执行 git push 前即因 rev-parse --git-dir 失败而中止并释放预约进入人工等待，不会触发 git push；即便原仓库在同轮毫秒级窗口内恢复可读，T5 推送的是固定提交哈希 \<target_sha\>:refs/heads/\<branch\>，对已指向同一 target_sha 的本地原仓库引用属于 Git 幂等空操作（Everything up-to-date，不改写任何对象或引用），随后即收敛至 done。常规重启与崩溃重启防重复推回已在测试第 11b、17、29、37 项充分覆盖。

12. **`[T5 / Round 3] T5-R3-07`（原审查级别：`minor`，位置：`tests/unit/delivery_gate.lua:975-998；tests/lib/harness.lua:818-826`）**
    - **原审查意见**：测试第 11b 项声称验证完成后重启不会重复通知，但夹具默认关闭 `auto_prompt_on_complete` 和 `notify_conductor_on_gate`，该用例只统计推回调用，未显式覆盖自动完成通报去重。
    - **裁决理由（`reject`）**：不存在实质测试缺口。01-spec.md「边界与错误处理」第 87 行与 task.md 测试点第 11 条明确要求「所有新闸门都要能从 state 恢复：守护进程重启后不丢失、不重复通知、不重复推回」，新交付闸门重启后的通知去重与禁推回已在显式开启 notify_conductor_on_gate=true 与 auto_prompt_on_complete=true 的第 11a 项（acceptance_failed）、第 35 项（partial_delivery 与 acceptance）及第 41 项（无 Discuss 时的 acceptance 弹窗去重）中完整断言；第 11b 项聚焦已推回 done 状态重启不重复执行 git push（代码层面 lua/daemon.lua:1744-1746,2654-2659 与 lua/handoff.lua:933-937 已通过 done:\<branch\> 去重键持久化并清除 pending_completion_notify，而完成通报送达恢复闭环本身属于第 2–5 批 F046/F047）。子用例注释措辞略宽属于轻微注释瑕疵，无需为此打回返工。

### 4.3 任务 T6（Round 1，共 2 条）
来源：[tasks/T6/review-1.json](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T6/review-1.json) / [tasks/T6/triage-1.json](file:///Users/adrian/.aiworkflow/oh-my-aiworkflow/修复第1批-验收把关/tasks/T6/triage-1.json)

13. **`[T6 / Round 1] T6-01`（原审查级别：`minor`，位置：`docs/PRD.md:54`）**
    - **原审查意见**：文档将验收后出现范围外改动统一描述为进入 `delivery_blocked`，但手动 `wf push-back` 在 `lua/main.lua:1816–1819` 中直接拒绝并返回错误，不修改等待状态，建议在条目内拆分说明。
    - **裁决理由（`reject`）**：非缺陷（纯表述拆分偏好）。docs/PRD.md 第 48–63 行统一说明共享交付检查（lua/delivery.lua:delivery.check）的 5 项条件及守护进程对应的等待闸门（第 2–4 项对应下方 4 行闸门表，第 5 项内联写明守护进程的 delivery_blocked 闸门与 retry/abort 动作，正如第 4 项内联写明守护进程自动重试汇总一次）；紧随其后的第 65 行已明确区分手动 CLI 与菜单在任一交付条件不满足时的行为（“手动 wf push-back 在交付条件不满足时列出原因并拒绝，菜单只列可推回的需求”），与 lua/daemon.lua:1915-1938 及 lua/main.lua:1815-1818 的实现完全一致，无需为在第 5 条内重复该区分而打回返工。

14. **`[T6 / Round 1] T6-02`（原审查级别：`minor`，位置：`docs/PRD.md:161`）**
    - **原审查意见**：“第 1 批对两个端到端入口仅做语法检查”与实际离线覆盖不符，因为 `tests/unit/harness_selftest.lua:228–318` 还在隔离环境中验证了未设置 `WF_ALLOW_LIVE_REX` 时的前置守卫报错退出。
    - **裁决理由（`reject`）**：非缺陷（符合已冻结 Spec 原文口径的细微措辞偏好）。docs/PRD.md:161“第 1 批对两个端到端入口仅做语法检查”直接对齐已冻结 01-spec.md:115 的批次边界表述（“两个端到端文件本批只做语法检查，不实际运行，合并前要在独立 Rex 服务上补跑”），用于说明本批未在真实 Rex 服务上跑这两套 E2E 流程。同节前文（docs/PRD.md:146-152）及第 161 行首句（“第 1 批改动覆盖测试隔离……”）已完整说明 117 项离线回归与两个 E2E 入口默认在产生副作用前拒绝运行的保护机制；tests/unit/harness_selftest.lua:228-318 仅在沙箱 setfenv 桩环境中触发文件顶部的 WF_ALLOW_LIVE_REX 守卫即报错退出，并未运行任何 E2E 业务流程。T6 五项测试点与 117 项离线测试均已全绿通过，无需打回返工。

---

## 5. 越界改动与风险说明

### 5.1 越界改动（`scope_drift`）
T1、T2、T6 严格限制在 `owns` 范围内，无越界改动；**T3、T4、T5 各有 1 个文件触发 `scope_drift`**，均经独立审查与裁决核实为合理改动：

1. **T3：`tests/fake_agent.sh`**（提交 `a19b794`，[tests/fake_agent.sh](file:///Users/adrian/aiw/oh-my-aiworkflow/修复第1批-验收把关/tests/fake_agent.sh#L46-L118)）
   - **改动内容**：为假代理脚本的 `codex` 分支补齐 `{"type":"turn.completed"}` 事件，为 `claude` 分支补齐 `"type":"result","subtype":"success","is_error":false` 字段（共 +6 / -2 行）。
   - **原因与评估**：T3 按 F074 收紧了 `agent.parse_output` 对三家 CLI 流式成功终态的校验；原 `fake_agent.sh` 缺少合法终态事件，同步修正属于任务简报明确允许的“与本任务行为直接相关的既有测试样本更新”。

2. **T4：`lua/git.lua`**（提交 `44c8b33`，[lua/git.lua](file:///Users/adrian/aiw/oh-my-aiworkflow/修复第1批-验收把关/lua/git.lua#L284-L290)）
   - **改动内容**：`git.candidate_tree` 复制临时索引文件时，将 `rex.exec({ "cp", "--", src_index, idx_path })` 改为 `rex.exec({ "cp", "-p", "--", src_index, idx_path })`（仅 1 处参数变更 + 2 行注释）。
   - **原因与评估**：T4 第 3 轮验收时曾偶发触发 `candidate_tree` 中文/空格等长就地修改用例失败；根因是同整秒提交并等长改写后，跨整秒执行不带 `-p` 的 `cp` 会令临时索引 `mtime` 大于文件 `mtime`，触发 Apple Git 的 racy-git 跳过重哈希漏检。`cp -p` 保留原索引 `mtime` 后连续 10/10 压测与全量 76 项测试全绿，不触碰真实 `.git/index`，经裁决（T4 `F5`）作为良性越界放行，请人类验收时重点复核确认。

3. **T5：`tests/unit/review_contract.lua`**（提交 `a8eed81`，[tests/unit/review_contract.lua](file:///Users/adrian/aiw/oh-my-aiworkflow/修复第1批-验收把关/tests/unit/review_contract.lua#L755-L824)）
   - **改动内容**：将第 758 行注释与第 822 行断言中汇总阶段第 2 次失败的 `waiting_kind` 由 `"error"` 更新为 `"summary_failed"`（共 +2 / -2 行）。
   - **原因与评估**：T5 按 Spec F009 将汇总阶段重试仍失败的等待闸门由通用 `error` 升级为专用 `summary_failed`，同步更新 T3 新增测试中的对应既有断言完全符合 Spec 第 8 条约束。

### 5.2 锁文件改动（`lockfiles_changed`）
- **无**（全部任务 `touches_lockfile: false`，`lockfiles_changed` 为空，未引入新依赖，兼容 Lua 5.1）。

### 5.3 人工接管（`escalated`）、跳过任务（`skipped`）与运行期控制记录
- **交互式人工接管写码（`escalated`）**：**无**。
- **跳过任务（`skipped`）**：**无**（6/6 全部完成）。
- **异常放行记录（`delivery_acceptances`）**：**无**。
- **运行期控制与恢复事件**：
  - **指挥额度交接**：`05:13:50Z`–`05:32:47Z` 因 `conductor_quota` 暂停并将指挥及只读裁决/汇总角色切换至 `agy_carbon`。
  - **运行预算追加（`budget_extended`）**：因多轮严格审查返工与挂钟耗时（旧版守护进程尚未合并 T4 的 `busy_seconds` 口径），人类于 `12:41:43Z`（T4 收敛期）与 `20:49:12Z`（T6 裁决/汇总前）批准延长运行预算。
  - **满轮收敛重试与直续裁决（`retry` / `triage_resumed`）**：T1、T4、T5 在第 3 轮经人工批准 `retry` 完成多轮审查意见修复；T4（`15:01:43Z`）与 T6（`20:49:12Z`）在 `triage` CLI 瞬时 `exit=1` 后通过 `triage_resumed` 原地恢复当轮裁决，未丢弃已完成写码与审查产物。

### 5.4 `warnings` 告警汇总（共 36 条）
`state.json` 中的 36 条告警按类别归并如下：
1. **原仓库未提交改动预检提示（1 条）**：`preflight: Origin repo has uncommitted changes (won't enter clone)`——开工时原仓库存在另一会话未提交改动，未进入本次隔离 clone，但合并回原仓库 `main` 时需注意文件重叠。
2. **越界改动记录（9 条）**：即 5.1 节所述的 3 处 `scope_drift` 在多轮验收时的重复记录（T3 `tests/fake_agent.sh` 3 条、T4 `lua/git.lua` 1 条、T5 `tests/unit/review_contract.lua` 5 条）。
3. **AGY 额度预检非阻塞告警（26 条）**：`agy usage unavailable: ...`（其中 21 条为 `loadCodeAssist: EOF` 瞬时网络抖动，2 条为空输出，3 条为 `agy usage` 输出多行额度表未命中单百分比正则但额度充足——最近一条显示 Gemini Weekly 剩余 84% / 5h 剩余 95%，Claude & GPT Weekly 剩余 73% / 5h 剩余 100%），未影响任务正确性。

### 5.5 风险说明与后续跟进项
1. **合并前需处理原仓库未提交改动冲突**：如 [01-spec.md](file:///Users/adrian/aiw/oh-my-aiworkflow/修复第1批-验收把关/docs/修复第1批-验收把关/01-spec.md#L114) 与 `preflight` 告警所示，原仓库 `/Users/adrian/Documents/oh-my-aiworkflow` 工作区中另一会话未提交的改动在 `lua/main.lua`、`lua/board.lua`、`lua/state.lua`、`rex/init.lua`、`tests/` 上与本批有重叠，合并前须先保存或提交原仓库工作区改动并解决冲突。
2. **合并前需在独立 Rex 服务补跑两套真实 E2E 测试**：按本批安全约束，执行期间未在当前工作的 Rex 服务上实际运行 `tests/run_e2e.lua` 与 `tests/run_gates_e2e.lua`（仅做语法检查与离线支架/前置守卫测试）；正式合并进 `main` 前，建议在**独立隔离的测试 Rex 服务**上显式设置 `WF_ALLOW_LIVE_REX=1` 补跑验证。
3. **后续第 2–5 批跟进项**：第 4 节 `reject` 条目中涉及的跨批次规划项——包括全控制面命令统一锁内事务更新（`F001`/`F002`）、汇总运行中 CR 在途拦截（`F011`）、运行中任务契约变更锁定与脏工作树安全变基（`F012`/`F020`/`F025`）、`url.*.pushInsteadOf` 本地传输协议限制（`F017`）、同轮重试角色输出文件隔离（`F033`/`F070`）、闸门持久化 `gate_id` 版本绑定（`F038`）、完成通报送达确认闭环（`F046`/`F047`）、换模型轮次计数（`F053` 剩余部分/`F069`）及 `docs_dir` 目录软链逃逸防护（`F081`）——均按总体 5 批计划留待第 2–5 批依次实施。

---

## 6. 合并建议

### 仓库与分支位置
- **本地原仓库**：`/Users/adrian/Documents/oh-my-aiworkflow`（基线分支：`main` @ `adb5529`）
- **隔离 Clone 仓库**：`/Users/adrian/aiw/oh-my-aiworkflow/修复第1批-验收把关`
- **需求分支**：`aiw/修复第1批-验收把关`

### 推回与合并操作步骤
1. **推回需求分支至本地原仓库**：
   - 若编排器已完成自动推回（当前配置 `auto_push_back_on_complete = true`），`aiw/修复第1批-验收把关` 已作为独立本地分支落入 `/Users/adrian/Documents/oh-my-aiworkflow`；若尚未推回或需人工确认推回，请在审阅本报告无误后执行 `wf` → **`Accept & Push Branch Back…`**（或 `wf push-back`）。
   - **安全保证**：该操作**仅**将需求分支 `aiw/修复第1批-验收把关` 推回本地原仓库作为独立分支，**不会**触碰原仓库当前检出分支、未提交改动或真实远端 `origin`。
2. **在原仓库审阅提交与差异**：
   ```sh
   cd /Users/adrian/Documents/oh-my-aiworkflow
   git status
   git log --oneline --stat main.."aiw/修复第1批-验收把关"
   git diff main..."aiw/修复第1批-验收把关"
   ```
3. **（建议）在独立测试 Rex 服务上补跑 E2E**：
   - 在不影响日常工作的**独立 Rex 服务**中，切换到 `aiw/修复第1批-验收把关` 分支（或在隔离 clone 中）执行：
   ```sh
   WF_ALLOW_LIVE_REX=1 rex do "$PWD/tests/run_e2e.lua"
   WF_ALLOW_LIVE_REX=1 rex do "$PWD/tests/run_gates_e2e.lua"
   ```
4. **处理原仓库未提交改动并合并进 `main`**：
   - 先妥善处理 `/Users/adrian/Documents/oh-my-aiworkflow` 工作区中另一会话的未提交改动（`git stash push -u` 或单独建分支提交），再合并需求分支：
   ```sh
   cd /Users/adrian/Documents/oh-my-aiworkflow
   git checkout main
   git merge --no-ff "aiw/修复第1批-验收把关"
   export PATH="$HOME/.local/bin:$PATH" && rex do "$PWD/tests/run_tests.lua" && sh -n bin/wf && sh -n bin/wf-wrap
   ```
5. **清理临时 Clone 与 Worktree**：
   - 确认合并无误且回归测试全绿后，再由人类自行决定通过 `wf` 菜单清理本次运行的临时 clone（`/Users/adrian/aiw/oh-my-aiworkflow/修复第1批-验收把关` 及 `.worktrees`）。
