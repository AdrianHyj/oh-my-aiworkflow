-- Verification gates:
--   1. Deterministic accept/test runner (runs accept_cmd & optional project test_cmd)
--   2. Diff generation + scope drift check + lockfile detection
--   3. Thrashing / no-progress breaker (compares normalized error signatures across rounds)
--   4. Structured review & triage result parsing and decision logic

local util = require("util")
local git = require("git")

local M = {}

function M.run_shell_check(cwd, cmd_str, log_path, timeout_sec)
  local ok_dir, merr = util.mkdir_p(util.dirname(log_path))
  if not ok_dir then return nil, merr end

  local r, err = rex.exec({ "sh", "-c", cmd_str }, {
    cwd = cwd,
    timeout = timeout_sec or 600,
  })
  if not r then
    util.atomic_write(log_path, "EXEC ERROR: " .. tostring(err) .. "\n")
    return {
      ok = false,
      exit_code = -1,
      timed_out = false,
      output = tostring(err),
      signature = util.error_signature(tostring(err)),
      log_path = log_path,
    }
  end

  local combined = ""
  if r.stdout and r.stdout ~= "" then combined = combined .. r.stdout end
  if r.stderr and r.stderr ~= "" then
    if combined ~= "" then combined = combined .. "\n--- STDERR ---\n" end
    combined = combined .. r.stderr
  end
  util.atomic_write(log_path, combined)

  return {
    ok = r.ok == true,
    exit_code = r.code or -1,
    timed_out = r.timed_out == true,
    output = combined,
    signature = r.ok and "ok" or util.error_signature(combined),
    log_path = log_path,
  }
end

function M.collect_diff_and_scope(wt_dir, diff_path, task, cfg)
  local diff_body, derr = git.generate_diff(wt_dir, diff_path, "HEAD")
  if not diff_body then return nil, derr end
  local changed = git.changed_files(wt_dir)
  local lock_pats = (cfg.settings and cfg.settings.lockfile_patterns) or {}
  local drift = git.check_scope_drift(changed, task.owns, lock_pats)
  local has_markers, marker_hits = git.has_conflict_markers(wt_dir, changed)
  return {
    diff_path = diff_path,
    diff_bytes = #diff_body,
    changed_files = changed,
    drift = drift,
    has_conflict_markers = has_markers,
    conflict_marker_hits = marker_hits,
  }
end

-- Record a failure signature on a task and decide whether thrashing breaker tripped.
-- If the same normalized error signature repeats `thrash_repeat_limit` times consecutively,
-- stop burning rounds and escalate early!
function M.record_failure_and_check_thrash(task, sig, cfg)
  local limit = (cfg.settings and cfg.settings.thrash_repeat_limit) or 2
  task.error_signatures = task.error_signatures or {}
  task.error_signatures[#task.error_signatures + 1] = sig
  local n = #task.error_signatures
  if limit <= 1 or n < limit then return false, 1 end
  local repeats = 1
  for i = n - 1, 1, -1 do
    if task.error_signatures[i] == sig then
      repeats = repeats + 1
    else
      break
    end
  end
  return repeats >= limit, repeats
end

-- Parse structured review output (prefers JSON file/stdout, validates required fields)
function M.parse_review(raw)
  local data, err = util.extract_json(raw)
  if type(data) ~= "table" then
    return nil, "invalid review JSON: " .. tostring(err)
  end
  if data.verdict ~= "pass" and data.verdict ~= "changes_requested" then
    return nil, "review verdict must be pass or changes_requested"
  end
  if type(data.findings) ~= "table" then
    data.findings = {}
  end
  return data
end

-- Parse structured triage output and verify every finding is accounted for
function M.parse_triage(raw, review_data)
  local data, err = util.extract_json(raw)
  if type(data) ~= "table" then
    return nil, "invalid triage JSON: " .. tostring(err)
  end
  if data.decision ~= "pass" and data.decision ~= "rework" and data.decision ~= "needs_spec_change" then
    return nil, "triage decision must be pass, rework, or needs_spec_change"
  end
  data.items = data.items or {}

  -- Recompute authoritative decision from item actions (never trust inconsistent summary)
  local has_spec, has_fix = false, false
  for _, item in ipairs(data.items) do
    if item.action == "needs_spec_change" then has_spec = true end
    if item.action == "fix" then has_fix = true end
  end
  if has_spec then
    data.decision = "needs_spec_change"
  elseif has_fix then
    data.decision = "rework"
  elseif review_data and review_data.findings and #review_data.findings == 0 then
    data.decision = "pass"
  end
  return data
end

-- Parse structured pre-dispatch plan & complexity review (`plan_review`) output,
-- deterministically enforcing `verdict = "revise"` whenever any blocker/major finding
-- or task assessment error (`complexity_ok == false` / `owns_ok == false` / `accept_cmd_ok == false`) exists.
function M.parse_plan_review(raw_or_table)
  local data, err
  if type(raw_or_table) == "table" then
    data = util.deepcopy(raw_or_table)
  else
    data, err = util.extract_json(raw_or_table or "")
  end
  if type(data) ~= "table" then
    return nil, "invalid plan_review JSON: " .. tostring(err)
  end
  if data.verdict ~= "approve" and data.verdict ~= "revise" then
    return nil, "plan_review verdict must be approve or revise"
  end
  if type(data.summary) ~= "string" then
    data.summary = ""
  end
  if type(data.task_assessments) ~= "table" then
    data.task_assessments = {}
  end
  if type(data.findings) ~= "table" then
    data.findings = {}
  end

  local must_revise = false
  local complexity_mismatches = 0
  for _, ta in ipairs(data.task_assessments) do
    if type(ta) == "table" then
      if ta.complexity_ok == false or (ta.recommended_complexity and ta.current_complexity and ta.recommended_complexity ~= ta.current_complexity) then
        ta.complexity_ok = false
        complexity_mismatches = complexity_mismatches + 1
        must_revise = true
      end
      if ta.owns_ok == false or ta.accept_cmd_ok == false then
        must_revise = true
      end
    end
  end
  for _, f in ipairs(data.findings) do
    if type(f) == "table" and (f.severity == "blocker" or f.severity == "major") then
      must_revise = true
    end
  end
  if must_revise then
    data.verdict = "revise"
  end
  data.complexity_mismatch_count = complexity_mismatches
  return data
end

local function coder_for_complexity(cfg, st, complexity, task_profile)
  if task_profile and task_profile ~= "" then return tostring(task_profile) end
  local rname = (complexity == "complex") and "code_complex" or "code_simple"
  if st and st.overrides and st.overrides[rname] then
    return tostring(st.overrides[rname])
  end
  local p = cfg and cfg.roles and cfg.roles[rname] and cfg.roles[rname].profile
  return tostring(p or rname)
end

function M.format_plan_review_markdown(review_data, cfg, st, prof)
  local verdict_label = (review_data.verdict == "approve")
    and "✓ 通过（方案、任务拆解与困难度评级合理，可交用户确认开工）"
    or "⚠ 建议修订后再开工（发现需调整的方案/拆解边界或任务困难度评级）"
  local reviewer_desc = prof
    and string.format("%s (%s/%s%s · 全新零记忆独立会话)", tostring(prof.name), tostring(prof.tool), tostring(prof.model), prof.effort and ("/" .. tostring(prof.effort)) or "")
    or "plan_review (全新零记忆独立会话)"

  local lines = {
    "# " .. tostring(st and st.work or "Workflow") .. " — 开工前方案与任务拆解独立评审报告",
    "",
    "- **评审结论**: " .. verdict_label,
    "- **评审模型**: " .. reviewer_desc,
    "- **评审时间**: " .. util.now_iso(),
    "- **问题统计**: 共 " .. tostring(#(review_data.findings or {})) .. " 条意见，困难度评级异议 " .. tostring(review_data.complexity_mismatch_count or 0) .. " 项",
    "",
    "## 1. 总体评审意见",
    "",
    tostring(review_data.summary or "(无摘要)"),
    "",
    "## 2. 子任务困难度评级（写码模型路由）与边界核验",
    "",
    "| 任务 | 原定难度 → 派发写码模型 | 评审建议难度 → 建议写码模型 | 难度核验 | `owns` 边界 | `accept_cmd` | 评审说明 |",
    "| --- | --- | --- | --- | --- | --- | --- |",
  }

  local by_tid = {}
  for _, tid in ipairs((st and st.task_order) or {}) do
    if st.tasks and st.tasks[tid] then by_tid[tid] = st.tasks[tid] end
  end
  for _, ta in ipairs(review_data.task_assessments or {}) do
    local tid = tostring(ta.task_id or "-")
    local t = by_tid[tid]
    local cur_c = tostring(ta.current_complexity or (t and t.complexity) or "-")
    local rec_c = tostring(ta.recommended_complexity or cur_c)
    local cur_m = coder_for_complexity(cfg, st, cur_c, t and t.profile)
    local rec_m = coder_for_complexity(cfg, st, rec_c, nil)
    local c_mark = (ta.complexity_ok ~= false) and "✓ 合理" or "⚠ 建议调整"
    local o_mark = (ta.owns_ok ~= false) and "✓" or "⚠"
    local a_mark = (ta.accept_cmd_ok ~= false) and "✓" or "⚠"
    local note = tostring(ta.note or ""):gsub("[\r\n|]+", " ")
    lines[#lines + 1] = string.format(
      "| %s | `%s` → `%s` | `%s` → `%s` | %s | %s | %s | %s |",
      tid, cur_c, cur_m, rec_c, rec_m, c_mark, o_mark, a_mark, note
    )
  end

  lines[#lines + 1] = ""
  lines[#lines + 1] = "## 3. 具体发现与调整建议"
  lines[#lines + 1] = ""
  if #(review_data.findings or {}) == 0 then
    lines[#lines + 1] = "- 无需要修改的发现项。"
  else
    for _, f in ipairs(review_data.findings) do
      local target = (f.task_id and f.task_id ~= "") and ("任务 `" .. tostring(f.task_id) .. "`") or "全局方案"
      lines[#lines + 1] = string.format(
        "- **[%s][%s] %s（%s）**：%s",
        tostring(f.id or "-"),
        tostring(f.severity or "info"),
        target,
        tostring(f.category or "spec"),
        tostring(f.issue or "")
      )
      lines[#lines + 1] = "  - **建议**: " .. tostring(f.suggestion or "")
    end
  end
  lines[#lines + 1] = ""
  return table.concat(lines, "\n")
end

return M
