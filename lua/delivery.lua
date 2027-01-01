-- Shared delivery gate evaluation for oh-my-aiworkflow v2.
-- Used identically by wf_daemon, `wf push-back`, Rex menus, and board helpers so
-- incomplete, frozen, failed, or post-acceptance mutated runs can never be delivered.

local util = require("util")
local config = require("config")
local dag = require("dag")
local git = require("git")
local state = require("state")

local M = {}

local function norm_docs_dir(d)
  local n = tostring(d or ""):gsub("\\", "/"):gsub("/+", "/")
  n = n:gsub("^%./", ""):gsub("^/+", ""):gsub("/+$", "")
  return n
end

local function clean_git_rel(p)
  if type(p) ~= "string" then return "" end
  local s = p
  while s:sub(1, 2) == "./" do
    s = s:sub(3)
  end
  s = s:gsub("/+$", "")
  return s
end

local function contains_token(haystack, token)
  if type(haystack) ~= "string" or type(token) ~= "string" or token == "" then
    return false
  end
  local esc = token:gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1")
  return (" " .. haystack .. " "):find("[^%w_]" .. esc .. "[^%w_]") ~= nil
end

function M.is_path_in_docs_dir(path, docs_dir)
  local nd = norm_docs_dir(docs_dir)
  if nd == "" then return false end
  -- Preserve raw bytes of Git repo-relative paths (including literal backslashes on POSIX)
  -- and match strictly against real '/' directory boundaries.
  local gp = clean_git_rel(path)
  if gp == "" then return false end
  return gp == nd or util.starts_with(gp, nd .. "/")
end

function M.summary_rel_path(st)
  local docs_dir = (type(st) == "table" and st.docs_dir) or ("docs/" .. tostring(type(st) == "table" and st.work or ""))
  local nd = norm_docs_dir(docs_dir)
  if nd == "" then return "03-summary.md" end
  return nd .. "/03-summary.md"
end

function M.is_full_commit_sha(sha)
  if type(sha) ~= "string" then return false end
  if #sha ~= 40 and #sha ~= 64 then return false end
  return sha:match("^[0-9a-f]+$") ~= nil
end

function M.validate_acceptance_baseline_sha(st)
  if type(st) ~= "table" then
    return false, "缺少状态对象"
  end
  local acc = type(st.acceptance) == "table" and st.acceptance or nil
  if not acc then
    return false, "尚未建立全量验收基线记录 (st.acceptance 缺失)"
  end
  local sha = acc.branch_sha
  if not M.is_full_commit_sha(sha) then
    return false, "验收基线 SHA (st.acceptance.branch_sha) 无效或为可移动引用: " .. tostring(sha or "nil")
  end
  if st.is_git ~= false and st.cloned and st.clone_dir and util.file_exists(util.join_path(st.clone_dir, ".git")) then
    local resolved, rerr = git.ref_sha(st.clone_dir, sha)
    if not resolved or resolved ~= sha then
      return false, string.format(
        "验收基线 SHA (%s) 在 clone 中无法解析为固定提交: %s",
        sha,
        tostring(rerr or resolved)
      )
    end
  end
  return true, sha
end

function M.is_acceptance_passed(acc)
  if type(acc) ~= "table" then
    return false, "缺少验收记录"
  end
  if acc.ok ~= true then
    return false, string.format("验收记录未明确通过 (ok=%s, status=%s)", tostring(acc.ok), tostring(acc.status or "nil"))
  end
  if acc.timed_out == true then
    return false, "验收记录状态矛盾 (ok=true 但 timed_out=true)"
  end
  if acc.status == "passed" then
    if tonumber(acc.exit_code) ~= 0 then
      return false, string.format("验收记录状态矛盾 (status=passed 但 exit_code=%s)", tostring(acc.exit_code))
    end
    return true, nil
  elseif acc.status == "not_configured" then
    if acc.exit_code ~= nil and tonumber(acc.exit_code) ~= 0 then
      return false, string.format("验收记录状态矛盾 (status=not_configured 但 exit_code=%s)", tostring(acc.exit_code))
    end
    return true, nil
  end
  return false, string.format("验收记录状态无效或矛盾 (ok=true, status=%s)", tostring(acc.status or "nil"))
end

function M.is_branch_error_acceptance(st)
  return type(st) == "table"
    and st.waiting_kind == "acceptance_failed"
    and type(st.acceptance) == "table"
    and st.acceptance.status == "branch_error"
end

function M.gate_allows_action(st, action)
  if type(st) ~= "table" or type(action) ~= "string" then return false end
  if action == "accept" and M.is_branch_error_acceptance(st) then
    return false
  end
  if type(st.waiting_options) == "table" and #st.waiting_options > 0 then
    return util.contains(st.waiting_options, action)
  end
  local wk = st.waiting_kind
  if wk == "acceptance_failed" or wk == "summary_failed" or wk == "partial_delivery" then
    return action == "retry" or action == "accept" or action == "abort"
  elseif wk == "nothing_delivered" or wk == "delivery_blocked" then
    return action == "retry" or action == "abort"
  end
  return false
end

function M.missing_summary_audit_disclosures(st, summary_text)
  local missing_descs = {}
  local missing_lines = {}
  if type(st) ~= "table" then
    return missing_descs, missing_lines
  end
  local clean = tostring(summary_text or "")
  local acc = type(st.acceptance) == "table" and st.acceptance or nil
  local is_legacy_pushed = (st.pushed_back == true and st.stage == "done" and acc == nil)
  local is_not_configured = (not is_legacy_pushed) and ((not acc) or (acc.status == "not_configured"))
  local stats = dag.completion_stats(st)
  local is_partial = (stats.skipped > 0)
  local da = type(st.delivery_acceptances) == "table" and st.delivery_acceptances or {}
  local has_partial_acc = type(da.partial_delivery) == "table" and da.partial_delivery.accepted == true
  local has_fail_acc = type(da.acceptance_failed) == "table" and da.acceptance_failed.accepted == true
  local has_sum_acc = type(da.summary_failed) == "table" and da.summary_failed.accepted == true

  if is_not_configured and not clean:find("未配置全量测试", 1, true) then
    missing_descs[#missing_descs + 1] = "缺少「未配置全量测试」说明"
    missing_lines[#missing_lines + 1] = "- 全量验收测试：未配置全量测试（project.toml 未设置 test_cmd，已跳过全量验收测试）"
  end

  if is_partial then
    local missing_partial_label = (clean:find("部分交付", 1, true) == nil)
    local missing_skipped_ids = {}
    for _, sid in ipairs(stats.skipped_ids or {}) do
      if not contains_token(clean, sid) then
        missing_skipped_ids[#missing_skipped_ids + 1] = sid
      end
    end
    if missing_partial_label or #missing_skipped_ids > 0 then
      missing_descs[#missing_descs + 1] = string.format(
        "缺少部分交付与跳过任务披露 (%s)",
        table.concat(stats.skipped_ids or {}, ", ")
      )
      missing_lines[#missing_lines + 1] = string.format(
        "- 部分交付范围：已完成 %d/%d 个任务，跳过 %d 个任务（%s）",
        stats.done, stats.total, stats.skipped, table.concat(stats.skipped_ids or {}, ", ")
      )
    end
  end

  if has_partial_acc then
    local skipped_str = table.concat(da.partial_delivery.skipped_ids or {}, ", ")
    local rec = string.format(
      "partial_delivery accepted at %s (skipped: %s)",
      tostring(da.partial_delivery.at or "-"),
      skipped_str ~= "" and skipped_str or "-"
    )
    if clean:find(rec, 1, true) == nil then
      missing_descs[#missing_descs + 1] = "缺少完整的 partial_delivery 用户接受记录"
      missing_lines[#missing_lines + 1] = "- 用户接受异常记录（partial_delivery）：" .. rec
    end
  end

  if has_fail_acc then
    local rec = string.format(
      "acceptance_failed accepted at %s (status=%s, exit=%s, branch_sha=%s)",
      tostring(da.acceptance_failed.at or "-"),
      tostring(da.acceptance_failed.status or "failed"),
      tostring(da.acceptance_failed.exit_code or "-"),
      tostring(da.acceptance_failed.branch_sha or "-"):sub(1, 12)
    )
    if clean:find(rec, 1, true) == nil then
      missing_descs[#missing_descs + 1] = "缺少完整的 acceptance_failed 用户接受记录"
      missing_lines[#missing_lines + 1] = "- 用户接受异常记录（acceptance_failed）：" .. rec
    end
  end

  if has_sum_acc then
    local rec = string.format(
      "summary_failed accepted at %s",
      tostring(da.summary_failed.at or "-")
    )
    if clean:find(rec, 1, true) == nil then
      missing_descs[#missing_descs + 1] = "缺少完整的 summary_failed 用户接受记录"
      missing_lines[#missing_lines + 1] = "- 用户接受异常记录（summary_failed）：" .. rec
    end
  end

  return missing_descs, missing_lines
end

function M.validate_summary_content(st, text, source_label)
  local label = source_label or "汇总报告 (03-summary.md)"
  if type(text) ~= "string" or util.trim(text) == "" then
    return false, label .. " 内容为空"
  end
  local missing_descs = M.missing_summary_audit_disclosures(st, text)
  if #missing_descs > 0 then
    return false, label .. " 缺少必需的交付审计披露: " .. table.concat(missing_descs, "；")
  end
  return true, nil
end

function M.has_valid_summary(st)
  if type(st) ~= "table" then return false, "缺少状态对象" end
  if type(st.summary_path) ~= "string" or util.trim(st.summary_path) == "" then
    return false, "缺少有效的验收汇总报告路径 (summary_path)"
  end
  if not util.file_exists(st.summary_path) then
    return false, "缓存汇总报告文件不存在: " .. tostring(st.summary_path)
  end
  local raw = util.read_file(st.summary_path)
  return M.validate_summary_content(st, raw, "缓存汇总报告 (" .. tostring(st.summary_path) .. ")")
end

function M.has_valid_branch_summary(st, target_sha)
  if type(st) ~= "table" then return false, "缺少状态对象" end
  if st.is_git == false or not st.cloned or not st.clone_dir or not st.branch then
    return true, nil
  end
  if not util.file_exists(util.join_path(st.clone_dir, ".git")) then
    return false, "clone 目录不存在"
  end
  local sha = target_sha
  if type(sha) ~= "string" or sha == "" then
    local resolved, rerr = git.ref_sha(st.clone_dir, "refs/heads/" .. st.branch)
    if not resolved then
      return false, "无法解析需求分支目标提交以校验汇总文件: " .. tostring(rerr)
    end
    sha = resolved
  end
  local summary_rel = M.summary_rel_path(st)
  local body, serr = git.show_file_at_ref(st.clone_dir, sha, summary_rel)
  if type(body) ~= "string" then
    return false, string.format("需求分支目标提交 (%s) 缺少 %s (%s)", sha:sub(1, 8), summary_rel, tostring(serr))
  end
  local ok_body, body_err = M.validate_summary_content(
    st,
    body,
    string.format("需求分支目标提交 (%s) 中的 %s", sha:sub(1, 8), summary_rel)
  )
  if not ok_body then
    return false, body_err, summary_rel
  end
  return true, nil, summary_rel
end

function M.is_partial_delivery_accepted(st, stats)
  if type(st) ~= "table" then return false end
  stats = stats or dag.completion_stats(st)
  if stats.skipped == 0 then return true end
  if stats.done == 0 then return false end
  local da = type(st.delivery_acceptances) == "table" and st.delivery_acceptances or nil
  local pa = da and type(da.partial_delivery) == "table" and da.partial_delivery or nil
  if not pa or pa.accepted ~= true then return false end
  local covered = {}
  for _, sid in ipairs(pa.skipped_ids or {}) do
    covered[sid] = true
  end
  for _, sid in ipairs(stats.skipped_ids or {}) do
    if not covered[sid] then return false end
  end
  return true
end

function M.is_acceptance_accepted(st)
  if type(st) ~= "table" then return false end
  local da = type(st.delivery_acceptances) == "table" and st.delivery_acceptances or nil
  local aa = da and type(da.acceptance_failed) == "table" and da.acceptance_failed or nil
  if not aa or aa.accepted ~= true then return false end
  local acc = type(st.acceptance) == "table" and st.acceptance or nil
  if not acc then return false end
  if acc.status == "branch_error" then
    return false
  end
  if st.is_git ~= false then
    local base_ok, base_sha = M.validate_acceptance_baseline_sha(st)
    if not base_ok then return false end
    if type(aa.branch_sha) ~= "string" or aa.branch_sha ~= base_sha then
      return false
    end
  elseif type(acc.branch_sha) == "string" and acc.branch_sha ~= "" then
    if type(aa.branch_sha) ~= "string" or aa.branch_sha ~= acc.branch_sha then
      return false
    end
  end
  return true
end

function M.is_summary_failed_accepted(st)
  if type(st) ~= "table" then return false end
  local da = type(st.delivery_acceptances) == "table" and st.delivery_acceptances or nil
  local sa = da and type(da.summary_failed) == "table" and da.summary_failed or nil
  return sa ~= nil and sa.accepted == true
end

-- Verify that after acceptance ran (or was accepted), no commits outside `docs_dir`
-- landed on the demand branch and that branch history was not rewritten.
-- Returns: ok (boolean), err_msg (string|nil), outside_files (table), target_sha (string|nil).
function M.check_post_acceptance_changes(st, opts)
  opts = opts or {}
  if type(st) ~= "table" then return true, nil, {}, nil end
  if st.is_git == false or not st.cloned or not st.clone_dir or not st.branch then
    return true, nil, {}, nil
  end
  if not util.file_exists(util.join_path(st.clone_dir, ".git")) then
    return true, nil, {}, nil
  end

  local ref_to_check = (type(opts.target_ref) == "string" and opts.target_ref ~= "")
    and opts.target_ref
    or ("refs/heads/" .. st.branch)
  local cur_sha, herr = git.ref_sha(st.clone_dir, ref_to_check)
  if not cur_sha then
    return false, "无法解析需求分支目标提交 " .. tostring(ref_to_check) .. ": " .. tostring(herr), {}, nil
  end

  local acc = type(st.acceptance) == "table" and st.acceptance or nil
  local acc_sha = acc and type(acc.branch_sha) == "string" and acc.branch_sha ~= "" and acc.branch_sha or nil
  if not acc_sha or acc_sha == "" then
    if opts.allow_missing_baseline == true then
      return true, nil, {}, cur_sha
    end
    return false, "缺少有效的验收基线 SHA (st.acceptance.branch_sha)，无法核验验收后分支改动", {}, cur_sha
  end

  local base_ok, base_err_or_sha = M.validate_acceptance_baseline_sha(st)
  if not base_ok then
    return false, tostring(base_err_or_sha), {}, cur_sha
  end
  acc_sha = base_err_or_sha

  if cur_sha == acc_sha then
    return true, nil, {}, cur_sha
  end

  local diff_res, derr = git.changed_files_between(st.clone_dir, acc_sha, cur_sha)
  if not diff_res then
    return false, "无法核对验收后需求分支改动: " .. tostring(derr), {}, cur_sha
  end
  if not diff_res.ancestor then
    return false, string.format(
      "验收后需求分支历史已偏离验收基线 (%s -> %s)，需重新验收",
      acc_sha:sub(1, 8), cur_sha:sub(1, 8)
    ), {}, cur_sha
  end

  local docs_dir = st.docs_dir or ("docs/" .. tostring(st.work or ""))
  local outside = {}
  for _, f in ipairs(diff_res.files or {}) do
    if not M.is_path_in_docs_dir(f, docs_dir) then
      outside[#outside + 1] = f
    end
  end
  if #outside > 0 then
    return false, string.format(
      "验收之后需求分支存在 docs_dir (%s) 以外的改动: %s",
      tostring(docs_dir),
      table.concat(outside, ", ")
    ), outside, cur_sha
  end
  return true, nil, {}, cur_sha
end

function M.format_acceptance_records(st)
  local notes = {}
  local da = type(st) == "table" and type(st.delivery_acceptances) == "table" and st.delivery_acceptances or nil
  if not da then return notes end
  if type(da.partial_delivery) == "table" and da.partial_delivery.accepted == true then
    local skipped = table.concat(da.partial_delivery.skipped_ids or {}, ", ")
    notes[#notes + 1] = string.format(
      "partial_delivery accepted at %s (skipped: %s)",
      tostring(da.partial_delivery.at or "-"),
      skipped ~= "" and skipped or "-"
    )
  end
  if type(da.acceptance_failed) == "table" and da.acceptance_failed.accepted == true then
    notes[#notes + 1] = string.format(
      "acceptance_failed accepted at %s (status=%s, exit=%s, branch_sha=%s)",
      tostring(da.acceptance_failed.at or "-"),
      tostring(da.acceptance_failed.status or "failed"),
      tostring(da.acceptance_failed.exit_code or "-"),
      tostring(da.acceptance_failed.branch_sha or "-"):sub(1, 12)
    )
  end
  if type(da.summary_failed) == "table" and da.summary_failed.accepted == true then
    notes[#notes + 1] = string.format(
      "summary_failed accepted at %s",
      tostring(da.summary_failed.at or "-")
    )
  end
  return notes
end

-- Deterministically ensure audit disclosures (unconfigured test_cmd, partial delivery skipped tasks,
-- and user delivery gate acceptances) are present in the archived 03-summary.md text.
-- Leaves all-green configured runs completely untouched.
function M.ensure_summary_audit_sections(st, summary_text)
  local clean = util.strip_trailing_whitespace(tostring(summary_text or ""))
  if clean == "" then return "" end
  if type(st) ~= "table" then
    return util.ends_with(clean, "\n") and clean or (clean .. "\n")
  end

  local _, missing = M.missing_summary_audit_disclosures(st, clean)
  if #missing > 0 then
    clean = clean:gsub("\n+$", "")
    clean = clean .. "\n\n## 交付审计记录（编排器自动补充）\n" .. table.concat(missing, "\n")
    clean = util.strip_trailing_whitespace(clean)
  end

  if not util.ends_with(clean, "\n") then
    clean = clean .. "\n"
  end
  return clean
end

local push_token_counter = 0

function M.new_push_token(source)
  push_token_counter = push_token_counter + 1
  return string.format("%s-%d-%d-%d", tostring(source or "push"), os.time(), push_token_counter, math.random(100000, 999999))
end

function M.current_pid()
  local pr = rex.exec({ "sh", "-c", "echo $PPID" })
  local pid = pr and pr.ok and tonumber(util.trim(pr.stdout)) or 0
  if pid and pid > 0 then
    return math.floor(pid)
  end
  return 0
end

function M.make_push_owner(source, now_ts)
  return {
    pid = M.current_pid(),
    started_epoch = tonumber(now_ts) or os.time(),
    source = tostring(source or "push"),
  }
end

-- Inspect an existing pending_push_sha reservation to distinguish an actively running
-- push process from a stale reservation left behind by a crashed/killed process.
function M.inspect_pending_push(cfg, st, now_ts)
  if type(st) ~= "table" or st.pushed_back == true or type(st.pending_push_sha) ~= "string" or st.pending_push_sha == "" then
    return { active = false, stale = false, reason = "none" }
  end
  local ttl = (cfg and cfg.settings and tonumber(cfg.settings.pending_push_ttl_seconds)) or 300
  if ttl <= 0 then ttl = 300 end
  local now = tonumber(now_ts) or os.time()
  local owner = type(st.pending_push_owner) == "table" and st.pending_push_owner or nil
  local pid = owner and tonumber(owner.pid) or 0
  local started = owner and tonumber(owner.started_epoch) or nil

  if pid and pid > 0 then
    if not util.is_pid_alive(pid) then
      return {
        active = false,
        stale = true,
        reason = string.format("previous push owner pid %d is no longer alive", math.floor(pid)),
        sha = st.pending_push_sha,
        token = st.pending_push_token,
        owner = owner,
      }
    end
    if started and (now - started) > ttl then
      return {
        active = false,
        stale = true,
        reason = string.format("push reservation expired (%ds > %ds TTL)", now - started, ttl),
        sha = st.pending_push_sha,
        token = st.pending_push_token,
        owner = owner,
      }
    end
    return {
      active = true,
      stale = false,
      reason = string.format("push owner pid %d is alive", math.floor(pid)),
      sha = st.pending_push_sha,
      token = st.pending_push_token,
      owner = owner,
    }
  end

  if started and (now - started) <= ttl then
    return {
      active = true,
      stale = false,
      reason = "push reservation within TTL",
      sha = st.pending_push_sha,
      token = st.pending_push_token,
      owner = owner,
    }
  end

  return {
    active = false,
    stale = true,
    reason = "push reservation lacks live owner pid and valid TTL",
    sha = st.pending_push_sha,
    token = st.pending_push_token,
    owner = owner,
  }
end

-- Check whether an already-landed target_sha is eligible to transition `disk_st` to `done`.
-- Re-evaluates all control-plane and target-commit invariants via shared delivery.check.
function M.can_finalize_landed_push(cfg, rdir, st, target_sha)
  if type(st) ~= "table" then
    return false, { "缺少状态对象 (state.json)" }, { codes = { missing_state = true } }
  end
  if type(target_sha) ~= "string" or target_sha == "" then
    return false, { "缺少已落地提交 SHA" }, { codes = { missing_target_sha = true } }
  end
  if st.stage == "aborted" then
    return false, { "需求已被终止 (stage=aborted)" }, { codes = { aborted = true } }
  end
  local ok_del, reasons, detail = M.check(cfg, rdir, st, {
    ignore_pending_push = true,
    verify_ref = target_sha,
  })
  if not ok_del then
    return false, reasons, detail
  end
  if st.is_git ~= false and detail and detail.target_sha and detail.target_sha ~= target_sha then
    return false, {
      string.format("目标提交 SHA 不一致 (%s != %s)", tostring(detail.target_sha):sub(1, 12), target_sha:sub(1, 12)),
    }, detail
  end
  return true, {}, detail
end

-- Evaluate whether a workflow run is eligible for final delivery / push-back.
-- Returns: ok (boolean), reasons (string array), detail (table with codes, stats, post_acceptance_outside, target_sha).
function M.check(cfg, rdir, st, opts)
  opts = opts or {}
  local reasons = {}
  local codes = {}
  local function block(code, msg)
    codes[code] = true
    reasons[#reasons + 1] = msg
  end

  if type(st) ~= "table" then
    block("missing_state", "缺少状态对象 (state.json)")
    return false, reasons, { codes = codes, stats = { total = 0, done = 0, skipped = 0, unfinished = 0 }, target_sha = nil }
  end

  if st.is_git == false then
    block("non_git", "纯讨论模式（非 Git 目录），没有可交付分支")
  end
  if st.stage == "aborted" then
    block("aborted", "需求已被终止 (stage=aborted)")
  end
  local has_git_clone = (st.is_git ~= false and st.cloned == true and type(st.clone_dir) == "string" and util.file_exists(util.join_path(st.clone_dir, ".git")))
  if st.is_git ~= false and not has_git_clone then
    block("not_cloned", "尚未创建本地工作 clone（请先批准计划并执行任务）")
  end

  if opts.allow_working_stage ~= true then
    if st.stage ~= "summary" and st.stage ~= "done" and st.stage ~= "aborted" then
      block("stage_not_ready", string.format("当前阶段为 '%s'，尚未完成验收与汇总流程", tostring(st.stage or "unknown")))
    end
  end

  -- 1. Any active model invocations or interactive escalation panes
  local active_count = 0
  local active_labels = {}
  for _, rec in pairs(st.active_runs or {}) do
    active_count = active_count + 1
    active_labels[#active_labels + 1] = string.format("%s:%s", tostring(rec and rec.task_id or "RUN"), tostring(rec and rec.phase or "run"))
  end
  table.sort(active_labels)
  if active_count > 0 then
    block("active_runs", string.format("仍有 %d 个正在运行的模型调用 (%s)", active_count, table.concat(active_labels, ", ")))
  end
  local esc_tasks = {}
  for _, tid in ipairs(st.task_order or {}) do
    local t = st.tasks and st.tasks[tid]
    if t and type(t.escalated_block_id) == "string" and t.escalated_block_id ~= "" then
      esc_tasks[#esc_tasks + 1] = tid
    end
  end
  if #esc_tasks > 0 then
    block("active_escalate", "存在正在人工接管的任务: " .. table.concat(esc_tasks, ", "))
  end

  -- 2. Dispatch frozen, conductor paused, or concurrent push already in progress
  if st.freeze_dispatch == true then
    block("freeze_dispatch", "派发处于冻结状态: " .. tostring(st.freeze_reason or "freeze_dispatch"))
  end
  if st.conductor_paused == true then
    block("conductor_paused", "指挥模型因额度暂停 (conductor_paused)")
  end
  if opts.ignore_pending_push ~= true and st.pushed_back ~= true and type(st.pending_push_sha) == "string" and st.pending_push_sha ~= "" then
    local pinfo = M.inspect_pending_push(cfg, st, opts.now_epoch)
    if pinfo.active then
      block("push_in_progress", string.format(
        "已有进行中的推回操作 (pending_push_sha=%s, %s)，禁止并发重复推回",
        st.pending_push_sha:sub(1, 12),
        tostring(pinfo.reason or "active")
      ))
    end
  end

  -- 3, 4, 5. Task completion stats
  local stats = dag.completion_stats(st)
  if stats.total == 0 then
    block("no_tasks", "尚未加载任何任务 (task_order 为空)")
  else
    if stats.unfinished > 0 then
      block("unfinished_tasks", "存在未完成任务: " .. table.concat(stats.unfinished_ids, ", "))
    end
    if stats.done == 0 then
      block("nothing_delivered", string.format("没有任何任务完成（已完成 0/%d，跳过 %d）", stats.total, stats.skipped))
    elseif stats.skipped > 0 and not M.is_partial_delivery_accepted(st, stats) then
      block("partial_delivery", string.format(
        "存在被跳过的任务 (%s)，尚未经用户确认接受部分交付",
        table.concat(stats.skipped_ids, ", ")
      ))
    end
  end

  -- 6. Full acceptance test / project.toml config / mandatory fixed baseline SHA for unpushed runs
  if opts.skip_acceptance_check ~= true then
    local acc = type(st.acceptance) == "table" and st.acceptance or nil
    if acc then
      local base_ok = true
      if st.is_git ~= false and st.pushed_back ~= true then
        local b_ok, b_err = M.validate_acceptance_baseline_sha(st)
        base_ok = b_ok
        if not b_ok then
          block("acceptance_missing", tostring(b_err))
        end
      end
      local pass_ok, pass_err = M.is_acceptance_passed(acc)
      if not pass_ok and not (base_ok and M.is_acceptance_accepted(st)) then
        if acc.status == "config_error" then
          block("acceptance_failed", "项目配置 project.toml 解析失败且未接受: " .. tostring(acc.error or "config error"))
        elseif acc.status == "branch_error" then
          block("acceptance_failed", "验收前工作树分支/工作区校验失败: " .. tostring(acc.error or "branch error"))
        elseif acc.timed_out or acc.status == "timeout" then
          block("acceptance_failed", string.format("全量验收测试超时且未接受 (cmd=%s)", tostring(acc.cmd or "-")))
        elseif acc.ok == false or acc.status == "failed" then
          block("acceptance_failed", string.format(
            "全量验收测试失败且未接受 (exit=%s, cmd=%s)",
            tostring(acc.exit_code or "-"),
            tostring(acc.cmd or "-")
          ))
        else
          block("acceptance_failed", "验收记录不完整或状态矛盾且未接受: " .. tostring(pass_err))
        end
      end
    else
      local specific_blocked = false
      if cfg and st.project then
        local pcfg, perr = config.load_project_config(cfg, st.project)
        if not pcfg then
          if not M.is_acceptance_accepted(st) then
            block("acceptance_failed", "项目配置 project.toml 解析失败: " .. tostring(perr))
            specific_blocked = true
          end
        elseif pcfg.test_cmd ~= nil and type(pcfg.test_cmd) ~= "string" then
          if not M.is_acceptance_accepted(st) then
            block("acceptance_failed", "项目配置 project.toml 中 test_cmd 类型无效")
            specific_blocked = true
          end
        elseif type(pcfg.test_cmd) == "string" and util.trim(pcfg.test_cmd) ~= "" then
          if not M.is_acceptance_accepted(st) then
            block("acceptance_missing", "尚未执行全量验收测试 (" .. pcfg.test_cmd .. ")")
            specific_blocked = true
          end
        end
      end
      if not specific_blocked and st.is_git ~= false and st.pushed_back ~= true then
        block("acceptance_missing", "尚未建立全量验收基线记录 (st.acceptance 缺失)")
      end
    end
  end

  -- 7. Post-acceptance commits outside docs_dir & resolve verified target_sha
  local post_outside = {}
  local target_sha = nil
  if has_git_clone then
    local ok_post, post_err, outside, cur_sha = M.check_post_acceptance_changes(st, {
      allow_missing_baseline = (st.pushed_back == true and st.stage == "done"),
      target_ref = opts.verify_ref,
    })
    post_outside = outside or {}
    target_sha = cur_sha
    if not ok_post then
      block("post_acceptance_changes", post_err)
    end
  end

  -- 8. Acceptance summary presence & audit disclosures (both archived summary and target commit blob in demand branch)
  if opts.skip_summary_check ~= true and not M.is_summary_failed_accepted(st) then
    local ok_cs, cs_err = M.has_valid_summary(st)
    if not ok_cs then
      block("summary_missing", tostring(cs_err or "缺少有效的验收汇总报告 (03-summary.md)") .. "，且未接受跳过汇总")
    elseif has_git_clone then
      local ok_bs, bs_err = M.has_valid_branch_summary(st, target_sha)
      if not ok_bs then
        block("summary_missing", tostring(bs_err) .. "，且未接受跳过汇总")
      end
    end
  end

  return #reasons == 0, reasons, {
    codes = codes,
    stats = stats,
    post_acceptance_outside = post_outside,
    target_sha = target_sha,
  }
end

-- List runs eligible to appear in the `Accept & Push Branch Back` menu.
function M.list_pushable_runs(cfg, runs)
  local list = runs or state.list_runs(cfg)
  local out = {}
  for _, entry in ipairs(list or {}) do
    local st = entry and entry.state
    if st and st.stage ~= "done" and st.pushed_back ~= true then
      local ok_del, _, detail = M.check(cfg, entry.rdir, st)
      if ok_del then
        out[#out + 1] = {
          rdir = entry.rdir,
          state = st,
          stats = detail and detail.stats or dag.completion_stats(st),
          target_sha = detail and detail.target_sha or nil,
        }
      end
    end
  end
  return out
end

return M
