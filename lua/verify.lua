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

return M
