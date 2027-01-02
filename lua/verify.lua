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

function M.collect_diff_and_scope(wt_dir, diff_path, task, cfg, opts)
  opts = opts or {}
  local base_ref = (task and type(task.base_sha) == "string" and task.base_sha ~= "") and task.base_sha or "HEAD"
  local cand, cerr = git.candidate_tree(wt_dir, base_ref, opts.index_path)
  if not cand then return nil, cerr end

  local max_bytes = opts.max_diff_bytes or (cfg and cfg.settings and cfg.settings.max_diff_bytes) or git.MAX_DIFF_BYTES
  local diff_body, truncated = git.format_candidate_patch(cand, wt_dir, max_bytes)
  if diff_path and diff_path ~= "" then
    local wok, werr = util.atomic_write(diff_path, diff_body)
    if not wok then return nil, werr end
  end

  local changed = cand.changed_files or {}
  local lock_pats = (cfg and cfg.settings and cfg.settings.lockfile_patterns) or {}
  local owns = (task and task.owns) or {}
  local drift = git.check_scope_drift(changed, owns, lock_pats)
  local has_markers, marker_hits = git.has_conflict_markers_in_diff(cand.diff)
  return {
    diff_path = diff_path,
    diff_bytes = #diff_body,
    raw_diff_bytes = #(cand.diff or ""),
    truncated = truncated,
    base_sha = cand.base_sha,
    tree = cand.tree,
    changed_files = changed,
    drift = drift,
    has_conflict_markers = has_markers,
    conflict_marker_hits = marker_hits,
  }
end

-- Extract worker-reported `NEEDS_SPEC_CHANGE:` lines from result-N.md.
-- Only matches lines that start with `NEEDS_SPEC_CHANGE:` (optional leading horizontal whitespace)
-- and have a non-empty reason that is not a negative/empty placeholder ("无", "none", etc.).
function M.extract_spec_change_notice(text)
  if type(text) ~= "string" or text == "" then return nil end
  local notices = {}
  for _, line in ipairs(util.split_lines(text)) do
    local rest = line:match("^[ \t]*NEEDS_SPEC_CHANGE:[ \t]*(.*)$")
    if rest ~= nil then
      local body = util.trim(rest)
      local check = util.trim((body:gsub("[%.。]+$", "")))
      local low = check:lower()
      if check ~= ""
        and check ~= "无"
        and low ~= "none"
        and low ~= "n/a"
        and low ~= "null"
        and low ~= "-"
        and low ~= "--"
      then
        notices[#notices + 1] = body
      end
    end
  end
  if #notices == 0 then return nil end
  return table.concat(notices, "\n")
end

function M.read_spec_change_notice(result_path)
  if type(result_path) ~= "string" or result_path == "" then
    return nil, "invalid result path"
  end
  if not util.file_exists(result_path) then
    return nil, "result file missing: " .. result_path
  end
  local raw, rerr = util.read_file(result_path)
  if not raw then
    return nil, "failed to read result file " .. result_path .. ": " .. tostring(rerr)
  end
  return M.extract_spec_change_notice(raw), nil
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

local VALID_SEVERITIES = {
  blocker = true,
  major = true,
  minor = true,
  nit = true,
}

local VALID_TRIAGE_ACTIONS = {
  fix = true,
  reject = true,
  needs_spec_change = true,
}

local VALID_ARBITER_CLASSIFICATIONS = {
  must_fix = true,
  scope_creep_reject = true,
  needs_spec_change = true,
}

local VALID_ARBITER_REVIEW_MODES = {
  locked_checklist = true,
  arbiter_takeover = true,
}

M.REVIEW_JSON_SHAPE = {
  arrays = { "findings" },
}

M.TRIAGE_JSON_SHAPE = {
  arrays = { "items" },
  nullable = { "spec_change_reason" },
}

M.REVIEW_ARBITER_JSON_SHAPE = {
  arrays = { "items", "target_files" },
  nullable = { "spec_change_reason", "ratchet_suggestion", "fix_instruction", "behavior_assertion" },
}

local function is_json_array(t)
  if type(t) ~= "table" then return false end
  local count = 0
  for k in pairs(t) do
    if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
      return false
    end
    count = count + 1
  end
  for i = 1, count do
    if t[i] == nil then return false end
  end
  return true
end

local function is_nonempty_string(v)
  return type(v) == "string" and util.trim(v) ~= ""
end

local function finding_mentions_test_coverage(f)
  if type(f) ~= "table" then return false end
  if f.severity ~= "blocker" and f.severity ~= "major" then
    return false
  end
  local hay = (tostring(f.issue or "") .. " " .. tostring(f.suggestion or "")):lower()
  return hay:find("test", 1, true) ~= nil
    or hay:find("coverage", 1, true) ~= nil
    or hay:find("assert", 1, true) ~= nil
    or hay:find("测试", 1, true) ~= nil
    or hay:find("覆盖", 1, true) ~= nil
    or hay:find("用例", 1, true) ~= nil
    or hay:find("断言", 1, true) ~= nil
end

local function next_synthetic_coverage_id(seen_ids)
  local base = "F-TEST-COVERAGE"
  if not seen_ids[base] then return base end
  local idx = 2
  while seen_ids[base .. "-" .. tostring(idx)] do
    idx = idx + 1
  end
  return base .. "-" .. tostring(idx)
end

-- Parse structured review output (accepts either a raw JSON string or an already-decoded table;
-- both paths go through the exact same strict validation).
function M.parse_review(raw)
  local data, err
  if type(raw) == "table" then
    data = util.deepcopy(raw)
  elseif type(raw) == "string" then
    data, err = util.extract_json(raw)
  else
    return nil, "invalid review JSON: expected string or table"
  end
  if type(data) ~= "table" then
    return nil, "invalid review JSON: " .. tostring(err or "decoded value is not an object")
  end

  if data.verdict ~= "pass" and data.verdict ~= "changes_requested" then
    return nil, "review verdict must be pass or changes_requested"
  end
  if not is_nonempty_string(data.summary) then
    return nil, "review summary must be a non-empty string"
  end
  if type(data.test_coverage_ok) ~= "boolean" then
    return nil, "review test_coverage_ok must be a boolean"
  end
  if not is_json_array(data.findings) then
    return nil, "review findings must be an array"
  end

  local seen_ids = {}
  local has_blocking = false
  local has_coverage_finding = false
  for i, f in ipairs(data.findings) do
    if type(f) ~= "table" then
      return nil, string.format("review findings[%d] must be an object", i)
    end
    if not is_nonempty_string(f.id) then
      return nil, string.format("review findings[%d].id must be a non-empty string", i)
    end
    local norm_id = util.trim(f.id)
    if seen_ids[norm_id] then
      return nil, string.format("review findings contains duplicate id: %s", norm_id)
    end
    seen_ids[norm_id] = true

    if type(f.severity) ~= "string" or not VALID_SEVERITIES[f.severity] then
      return nil, string.format("review findings[%d].severity must be blocker, major, minor, or nit (got %s)", i, tostring(f.severity))
    end
    if not is_nonempty_string(f.location) then
      return nil, string.format("review findings[%d].location must be a non-empty string", i)
    end
    if not is_nonempty_string(f.issue) then
      return nil, string.format("review findings[%d].issue must be a non-empty string", i)
    end
    if not is_nonempty_string(f.suggestion) then
      return nil, string.format("review findings[%d].suggestion must be a non-empty string", i)
    end

    if f.severity == "blocker" or f.severity == "major" then
      has_blocking = true
    end
    if finding_mentions_test_coverage(f) then
      has_coverage_finding = true
    end
  end

  -- Guard: test_coverage_ok=false with no corresponding finding must synthesize a major finding
  -- so the task always enters triage and can never merge directly.
  if data.test_coverage_ok == false and not has_coverage_finding then
    local synth_id = next_synthetic_coverage_id(seen_ids)
    seen_ids[synth_id] = true
    data.findings[#data.findings + 1] = {
      id = synth_id,
      severity = "major",
      location = "tests",
      issue = "Reviewer marked test_coverage_ok=false without providing a test coverage finding",
      suggestion = "Verify all test_points are covered by real tests and add missing test coverage",
    }
    has_blocking = true
  end

  -- Guard: verdict=pass with any blocker/major finding or test_coverage_ok=false
  -- must still be treated as changes_requested.
  if data.verdict == "pass" and (has_blocking or data.test_coverage_ok == false) then
    data.verdict = "changes_requested"
  end

  if data.verdict == "changes_requested" and #data.findings == 0 then
    return nil, "review verdict is changes_requested but findings is empty"
  end

  return data
end

-- Parse structured triage output (accepts string or table) and verify every finding is accounted for.
function M.parse_triage(raw, review_data)
  if type(review_data) ~= "table" or not is_json_array(review_data.findings) then
    return nil, "missing or invalid review_data for triage validation"
  end

  local expected_ids = {}
  local expected_order = {}
  for i, f in ipairs(review_data.findings) do
    if type(f) ~= "table" or not is_nonempty_string(f.id) then
      return nil, string.format("review_data findings[%d] missing valid id", i)
    end
    local fid = util.trim(f.id)
    if expected_ids[fid] then
      return nil, "review_data contains duplicate finding id: " .. fid
    end
    expected_ids[fid] = true
    expected_order[#expected_order + 1] = fid
  end
  if #expected_order == 0 then
    return nil, "review_data has no findings to triage"
  end

  local data, err
  if type(raw) == "table" then
    data = util.deepcopy(raw)
  elseif type(raw) == "string" then
    data, err = util.extract_json(raw)
  else
    return nil, "invalid triage JSON: expected string or table"
  end
  if type(data) ~= "table" then
    return nil, "invalid triage JSON: " .. tostring(err or "decoded value is not an object")
  end

  if data.decision ~= "pass" and data.decision ~= "rework" and data.decision ~= "needs_spec_change" then
    return nil, "triage decision must be pass, rework, or needs_spec_change"
  end
  if not is_nonempty_string(data.summary) then
    return nil, "triage summary must be a non-empty string"
  end
  if data.spec_change_reason ~= nil and type(data.spec_change_reason) ~= "string" then
    return nil, "triage spec_change_reason must be string or null"
  end
  if not is_json_array(data.items) then
    return nil, "triage items must be an array"
  end
  if #data.items == 0 then
    return nil, "triage items must not be empty"
  end

  local seen_ids = {}
  local has_spec, has_fix = false, false
  local spec_reasons = {}

  for i, item in ipairs(data.items) do
    if type(item) ~= "table" then
      return nil, string.format("triage items[%d] must be an object", i)
    end
    if not is_nonempty_string(item.finding_id) then
      return nil, string.format("triage items[%d].finding_id must be a non-empty string", i)
    end
    local fid = util.trim(item.finding_id)
    if not expected_ids[fid] then
      return nil, string.format("triage items[%d] references unknown finding_id: %s", i, fid)
    end
    if seen_ids[fid] then
      return nil, string.format("triage items contains duplicate finding_id: %s", fid)
    end
    seen_ids[fid] = true

    if type(item.action) ~= "string" or not VALID_TRIAGE_ACTIONS[item.action] then
      return nil, string.format("triage items[%d].action must be fix, reject, or needs_spec_change (got %s)", i, tostring(item.action))
    end
    if not is_nonempty_string(item.reason) then
      return nil, string.format("triage items[%d].reason must be a non-empty string", i)
    end

    if item.action == "needs_spec_change" then
      has_spec = true
      spec_reasons[#spec_reasons + 1] = util.trim(item.reason)
    elseif item.action == "fix" then
      has_fix = true
    end
  end

  local missing = {}
  for _, fid in ipairs(expected_order) do
    if not seen_ids[fid] then
      missing[#missing + 1] = fid
    end
  end
  if #missing > 0 then
    return nil, "triage missing finding_id(s): " .. table.concat(missing, ", ")
  end

  -- Recompute authoritative decision strictly from item actions:
  -- needs_spec_change > rework (any fix) > pass (all reject).
  if has_spec then
    data.decision = "needs_spec_change"
    if not is_nonempty_string(data.spec_change_reason) then
      data.spec_change_reason = table.concat(spec_reasons, "; ")
    end
  elseif has_fix then
    data.decision = "rework"
    data.spec_change_reason = nil
  else
    data.decision = "pass"
    data.spec_change_reason = nil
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

-- Parse structured Anti-Scope-Creep Review Arbiter (`review_arbiter`, Task 2 of `独立总审`) output:
--   - Validates 1:1 coverage over `review_data.findings` (no missing/duplicate/unknown finding_id).
--   - Enforces `@poteto` Harness Engineering fields (`fix_instruction` + `behavior_assertion`) on every `must_fix`.
--   - Deterministically recomputes `decision`: `needs_spec_change` > `converge_rework` (any `must_fix`) > `pass` (all `scope_creep_reject`).
function M.parse_review_arbiter(raw, review_data)
  if type(review_data) ~= "table" or not is_json_array(review_data.findings) then
    return nil, "missing or invalid review_data for review_arbiter validation"
  end

  local expected_ids = {}
  local expected_order = {}
  local finding_by_id = {}
  for i, f in ipairs(review_data.findings) do
    if type(f) ~= "table" or not is_nonempty_string(f.id) then
      return nil, string.format("review_data findings[%d] missing valid id", i)
    end
    local fid = util.trim(f.id)
    if expected_ids[fid] then
      return nil, "review_data contains duplicate finding id: " .. fid
    end
    expected_ids[fid] = true
    expected_order[#expected_order + 1] = fid
    finding_by_id[fid] = f
  end
  if #expected_order == 0 then
    return nil, "review_data has no findings to arbitrate"
  end

  local data, err
  if type(raw) == "table" then
    data = util.deepcopy(raw)
  elseif type(raw) == "string" then
    data, err = util.extract_json(raw)
  else
    return nil, "invalid review_arbiter JSON: expected string or table"
  end
  if type(data) ~= "table" then
    return nil, "invalid review_arbiter JSON: " .. tostring(err or "decoded value is not an object")
  end

  if data.decision ~= "pass" and data.decision ~= "converge_rework" and data.decision ~= "needs_spec_change" then
    return nil, "review_arbiter decision must be pass, converge_rework, or needs_spec_change"
  end
  if not is_nonempty_string(data.summary) then
    return nil, "review_arbiter summary must be a non-empty string"
  end
  if type(data.review_mode) ~= "string" or not VALID_ARBITER_REVIEW_MODES[data.review_mode] then
    return nil, "review_arbiter review_mode must be locked_checklist or arbiter_takeover"
  end
  if not is_nonempty_string(data.review_mode_reason) then
    return nil, "review_arbiter review_mode_reason must be a non-empty string"
  end
  if data.spec_change_reason ~= nil and type(data.spec_change_reason) ~= "string" then
    return nil, "review_arbiter spec_change_reason must be string or null"
  end
  if data.ratchet_suggestion ~= nil and type(data.ratchet_suggestion) ~= "string" then
    return nil, "review_arbiter ratchet_suggestion must be string or null"
  end
  if not is_json_array(data.items) or #data.items == 0 then
    return nil, "review_arbiter items must be a non-empty array"
  end

  local seen_ids = {}
  local has_spec, has_fix = false, false
  local spec_reasons = {}

  for i, item in ipairs(data.items) do
    if type(item) ~= "table" then
      return nil, string.format("review_arbiter items[%d] must be an object", i)
    end
    if not is_nonempty_string(item.finding_id) then
      return nil, string.format("review_arbiter items[%d].finding_id must be a non-empty string", i)
    end
    local fid = util.trim(item.finding_id)
    if not expected_ids[fid] then
      return nil, string.format("review_arbiter items[%d] references unknown finding_id: %s", i, fid)
    end
    if seen_ids[fid] then
      return nil, string.format("review_arbiter items contains duplicate finding_id: %s", fid)
    end
    seen_ids[fid] = true
    item.finding_id = fid

    if type(item.classification) ~= "string" or not VALID_ARBITER_CLASSIFICATIONS[item.classification] then
      return nil, string.format("review_arbiter items[%d].classification invalid: %s", i, tostring(item.classification))
    end
    if not is_nonempty_string(item.reason) then
      return nil, string.format("review_arbiter items[%d].reason must be a non-empty string", i)
    end
    if item.target_files == nil then
      item.target_files = {}
    elseif not is_json_array(item.target_files) then
      return nil, string.format("review_arbiter items[%d].target_files must be an array", i)
    else
      local cleaned_tf = {}
      for j, tf in ipairs(item.target_files) do
        if type(tf) ~= "string" then
          return nil, string.format("review_arbiter items[%d].target_files[%d] must be string", i, j)
        end
        local tr = util.trim(tf)
        if tr ~= "" then cleaned_tf[#cleaned_tf + 1] = tr end
      end
      item.target_files = cleaned_tf
    end

    if item.classification == "must_fix" then
      has_fix = true
      if not is_nonempty_string(item.fix_instruction) then
        return nil, string.format("review_arbiter items[%d] (must_fix %s) requires non-empty fix_instruction", i, fid)
      end
      if not is_nonempty_string(item.behavior_assertion) then
        return nil, string.format("review_arbiter items[%d] (must_fix %s) requires non-empty behavior_assertion", i, fid)
      end
      if #item.target_files == 0 then
        local orig = finding_by_id[fid]
        local loc_file = orig and type(orig.location) == "string" and orig.location:match("^([^:%s;，；]+)") or nil
        if loc_file and loc_file ~= "" then
          item.target_files = { loc_file }
        end
      end
    elseif item.classification == "needs_spec_change" then
      has_spec = true
      spec_reasons[#spec_reasons + 1] = util.trim(item.reason)
      item.fix_instruction = nil
      item.behavior_assertion = nil
    else
      item.fix_instruction = nil
      item.behavior_assertion = nil
      item.target_files = {}
    end
  end

  local missing = {}
  for _, fid in ipairs(expected_order) do
    if not seen_ids[fid] then missing[#missing + 1] = fid end
  end
  if #missing > 0 then
    return nil, "review_arbiter missing finding_id(s): " .. table.concat(missing, ", ")
  end

  -- Deterministic decision recomputation
  if has_spec then
    data.decision = "needs_spec_change"
    if not is_nonempty_string(data.spec_change_reason) then
      data.spec_change_reason = table.concat(spec_reasons, "; ")
    end
  elseif has_fix then
    data.decision = "converge_rework"
    data.spec_change_reason = nil
  else
    data.decision = "pass"
    data.spec_change_reason = nil
  end

  return data
end

function M.format_review_arbiter_markdown(arb_data, review_data, st, task, round, prof)
  local tid = tostring(task and task.id or "-")
  local decision_label
  if arb_data.decision == "pass" then
    decision_label = "✓ 直接放行合回（裁定本轮审查意见均属范围扩散/非阻塞项，测试与冻结规格已达标）"
  elseif arb_data.decision == "needs_spec_change" then
    decision_label = "⏸ 冻结请示（存在产品规格矛盾，需人类拍板）"
  else
    decision_label = "🔒 启动第 " .. tostring((tonumber(round) or 3) + 1) .. " 轮「总审锁定核销模式（Locked-Checklist Mode）」"
  end

  local arb_desc = prof
    and string.format("%s (%s/%s%s · 全新零记忆独立总审)", tostring(prof.name), tostring(prof.tool), tostring(prof.model), prof.effort and ("/" .. tostring(prof.effort)) or "")
    or "review_arbiter (全新零记忆独立总审)"
  local mode_desc = (arb_data.review_mode == "arbiter_takeover")
    and "独立总审直接接管复审 (`arbiter_takeover`：由总审模型零记忆执行闭环核销)"
    or "原审查模型按锁定清单复审 (`locked_checklist`：禁开放式找茬，仅核销锁定项与 Deslop 红线)"

  local fmap = {}
  for _, f in ipairs((review_data and review_data.findings) or {}) do
    if type(f) == "table" and f.id then fmap[util.trim(f.id)] = f end
  end

  local must_fixes = {}
  local sealed = {}
  local spec_items = {}
  for _, it in ipairs(arb_data.items or {}) do
    if it.classification == "must_fix" then
      must_fixes[#must_fixes + 1] = it
    elseif it.classification == "needs_spec_change" then
      spec_items[#spec_items + 1] = it
    else
      sealed[#sealed + 1] = it
    end
  end

  local lines = {
    string.format("# %s / %s (Round %s) — 独立总审防扩散仲裁与收敛方案报告", tostring(st and st.work or "Workflow"), tid, tostring(round or 3)),
    "",
    "- **仲裁结论**: " .. decision_label,
    "- **独立总审模型**: " .. arb_desc,
    "- **下一轮复审模式**: " .. mode_desc .. "（理由：" .. tostring(arb_data.review_mode_reason or "-") .. "）",
    string.format("- **条目切分**: 核准必修 `must_fix` **%d** 项 ｜ 封存范围扩散 `scope_creep_reject` **%d** 项 ｜ 规格变更 **%d** 项", #must_fixes, #sealed, #spec_items),
    "",
    "## 1. 仲裁综述",
    "",
    tostring(arb_data.summary or "(无摘要)"),
    "",
    "## 2. 锁定返工核销清单（Approved Fixes · 遵循 `@poteto` 外部行为与根因护栏）",
    "",
  }

  if #must_fixes == 0 then
    lines[#lines + 1] = "- 无需要返工的真实缺陷。"
  else
    for _, it in ipairs(must_fixes) do
      local orig = fmap[it.finding_id] or {}
      local tfiles = (#(it.target_files or {}) > 0) and table.concat(it.target_files, ", ") or tostring(orig.location or "-")
      lines[#lines + 1] = string.format("- **[%s]**（原级别 `%s`，允许修改范围：`%s`）：%s", it.finding_id, tostring(orig.severity or "-"), tfiles, tostring(it.reason or ""))
      lines[#lines + 1] = "  - **最小根因修复指令**: " .. tostring(it.fix_instruction or "")
      lines[#lines + 1] = "  - **外部行为契约断言 (Prove It Works)**: " .. tostring(it.behavior_assertion or "")
    end
  end

  lines[#lines + 1] = ""
  lines[#lines + 1] = "## 3. 已封存范围扩散与禁提黑名单（Sealed Scope-Creep Blacklist）"
  lines[#lines + 1] = ""
  if #sealed == 0 then
    lines[#lines + 1] = "- 无被封存的范围扩散项。"
  else
    for _, it in ipairs(sealed) do
      local orig = fmap[it.finding_id] or {}
      lines[#lines + 1] = string.format("- **[%s]**（原报 `%s` · `%s`）：%s", it.finding_id, tostring(orig.severity or "-"), tostring(orig.location or "-"), tostring(it.reason or ""))
    end
  end

  if is_nonempty_string(arb_data.ratchet_suggestion) then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## 4. 可固化防回归棘轮建议（Review-to-Lint Ratchet · ≤10 行确定性护栏）"
    lines[#lines + 1] = ""
    lines[#lines + 1] = util.trim(arb_data.ratchet_suggestion)
  end

  lines[#lines + 1] = ""
  return table.concat(lines, "\n")
end

return M
