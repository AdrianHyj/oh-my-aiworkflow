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

M.REVIEW_JSON_SHAPE = {
  arrays = { "findings" },
}

M.TRIAGE_JSON_SHAPE = {
  arrays = { "items" },
  nullable = { "spec_change_reason" },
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

return M
