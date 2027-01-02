-- Live ANSI box-drawing progress board ("进度框框") for oh-my-aiworkflow v2.
-- Shows AT A GLANCE:
--   1. Overall project stage & progress bar
--   2. Currently active Agent(s): WHO (profile + tool/model), WHICH step (1/4..4/4),
--      HOW LONG it has been running, and WHAT it is concretely doing right now
--   3. Per-task 4-step pipeline (`①写码 → ②测试 → ③审查 → ④合回`) + agent history + live file/test/review facts
--   4. Responsive layout: full wide box on Mac (>=92 cols) AND zero-wrap compact cards on iPhone/narrow panes (<92 cols).

local util = require("util")
local state = require("state")
local dag = require("dag")
local rexc = require("rex_compat")
local stream_view = require("stream_view")
local handoff = require("handoff")

local M = {}

local ANSI = {
  reset  = "\27[0m",
  bold   = "\27[1m",
  dim    = "\27[2m",
  cyan   = "\27[36m",
  bcyan  = "\27[1;36m",
  green  = "\27[32m",
  bgreen = "\27[1;32m",
  yellow = "\27[1;33m",
  red    = "\27[1;31m",
  blue   = "\27[34m",
}

local STAGE_LABELS = {
  intake        = "初始化",
  discuss       = "需求讨论",
  plan          = "已分拆待评审",
  plan_review   = "方案拆解评审中",
  plan_reviewed = "已评审待你拍板",
  dispatch      = "准备派发",
  working       = "并行执行中",
  verify        = "检验裁决中",
  summary       = "汇总报告中",
  done          = "全部完成",
  aborted       = "已终止",
}

local function strip_ansi(s)
  if type(s) ~= "string" then return "" end
  return (s:gsub("\27%[[0-9;?]*[A-Za-z]", ""))
end

local function sanitize_line(s)
  if type(s) ~= "string" then return "" end
  return (s:gsub("[\r\n\t]+", " "))
end

-- Return (byte_len, cell_width) for the UTF-8 codepoint starting at s[i].
local function utf8_char_metrics(s, i)
  local b1 = s:byte(i)
  if not b1 then return 0, 0 end
  if b1 < 0x80 then
    if b1 < 0x20 or b1 == 0x7F then return 1, 0 end
    return 1, 1
  elseif b1 >= 0xC2 and b1 <= 0xDF then
    return 2, 1
  elseif b1 >= 0xE0 and b1 <= 0xEF then
    local b2 = s:byte(i + 1) or 0
    -- U+2000..U+2BFF (arrows, box-drawing ─│┌┐└┘, blocks █░■□, bullets ●○✓⏸▶): width 1
    if b1 == 0xE2 then
      return 3, 1
    end
    -- CJK symbols/ideographs & fullwidth forms (U+3000..U+FFEF): width 2
    if b1 >= 0xE3 then
      return 3, 2
    end
    if b1 == 0xE1 and b2 >= 0x84 and b2 <= 0x87 then
      return 3, 2
    end
    return 3, 1
  elseif b1 >= 0xF0 and b1 <= 0xF4 then
    return 4, 2
  end
  return 1, 1
end

function M.display_width(s)
  local clean = strip_ansi(s)
  local i = 1
  local n = #clean
  local w = 0
  while i <= n do
    local step, cw = utf8_char_metrics(clean, i)
    if step <= 0 then break end
    w = w + cw
    i = i + step
  end
  return w
end

function M.clip_plain(s, max_cols)
  s = sanitize_line(s or "")
  if max_cols <= 0 then return "" end
  if M.display_width(s) <= max_cols then return s end
  if max_cols <= 1 then return "…" end

  local target = max_cols - 1
  local i = 1
  local n = #s
  local w = 0
  local last_end = 0
  while i <= n do
    local step, cw = utf8_char_metrics(s, i)
    if step <= 0 then break end
    if w + cw > target then break end
    w = w + cw
    last_end = i + step - 1
    i = i + step
  end
  return s:sub(1, last_end) .. "…"
end

function M.pad_plain(s, width)
  local clipped = M.clip_plain(s, width)
  local w = M.display_width(clipped)
  if w < width then
    return clipped .. string.rep(" ", width - w)
  end
  return clipped
end

-- Wrap plain text onto at most `max_lines` lines of `max_cols` display width (UTF-8 boundary safe).
function M.wrap_plain(s, max_cols, max_lines)
  s = sanitize_line(s or "")
  max_cols = math.max(8, max_cols or 60)
  max_lines = math.max(1, max_lines or 2)
  if s == "" then return { "" } end

  local lines = {}
  local pos = 1
  local n = #s
  while pos <= n do
    if #lines == max_lines - 1 then
      lines[#lines + 1] = M.clip_plain(s:sub(pos), max_cols)
      break
    end
    local i = pos
    local w = 0
    local last_end = pos - 1
    while i <= n do
      local step, cw = utf8_char_metrics(s, i)
      if step <= 0 then break end
      if w + cw > max_cols then break end
      w = w + cw
      last_end = i + step - 1
      i = i + step
    end
    if last_end < pos then
      local step = utf8_char_metrics(s, pos)
      last_end = pos + math.max(1, step) - 1
    end
    lines[#lines + 1] = s:sub(pos, last_end)
    pos = last_end + 1
    while pos <= n and s:byte(pos) == 32 do pos = pos + 1 end
  end
  return lines
end

local function paint(text, color_key)
  if not color_key or not ANSI[color_key] then return text end
  return ANSI[color_key] .. text .. ANSI.reset
end

local function fmt_duration(sec)
  sec = tonumber(sec) or 0
  if sec < 0 then sec = 0 end
  sec = math.floor(sec)
  if sec < 60 then
    return string.format("%ds", sec)
  elseif sec < 3600 then
    return string.format("%dm%02ds", math.floor(sec / 60), sec % 60)
  else
    return string.format("%dh%02dm", math.floor(sec / 3600), math.floor((sec % 3600) / 60))
  end
end

local function make_progress_bar(done_cnt, total_cnt, bar_width)
  bar_width = bar_width or 10
  if total_cnt <= 0 then
    return "[" .. string.rep("░", bar_width) .. "] 0/0"
  end
  local filled = math.floor((done_cnt * bar_width) / total_cnt + 0.0001)
  if filled > bar_width then filled = bar_width end
  if filled < 0 then filled = 0 end
  local pct = math.floor((done_cnt * 100) / total_cnt + 0.5)
  return string.format(
    "[%s%s] %d/%d (%d%%)",
    string.rep("█", filled),
    string.rep("░", bar_width - filled),
    done_cnt,
    total_cnt,
    pct
  )
end

local function inspect_worktree(wt_dir, cache)
  if type(wt_dir) ~= "string" or wt_dir == "" then return nil end
  if cache and cache[wt_dir] ~= nil then return cache[wt_dir] or nil end
  if not util.file_exists(util.join_path(wt_dir, ".git")) then
    if cache then cache[wt_dir] = false end
    return nil
  end
  local r = rex.exec({ "git", "status", "--porcelain" }, { cwd = wt_dir, timeout = 2 })
  if not r or not r.ok then
    if cache then cache[wt_dir] = false end
    return nil
  end
  local files = {}
  for _, line in ipairs(util.split_lines(r.stdout)) do
    local t = util.trim(line)
    if t ~= "" then
      local fname = t:match("^%S+%s+(.+)$") or t
      files[#files + 1] = util.basename(fname)
    end
  end
  local info = { count = #files, basenames = files }
  if cache then cache[wt_dir] = info end
  return info
end

-- Gather rich disk artifacts for a task (coder time, pytest summary, review findings, triage decision).
local function inspect_task_artifacts(rdir, tid, round)
  local out = {}
  if not rdir or not tid then return out end
  local rnd = math.max(1, tonumber(round) or 1)
  local tdir = state.task_dir(rdir, tid)

  local m_complex = util.read_json(util.join_path(tdir, string.format("meta-code_complex-r%d.json", rnd)))
  local m_simple = util.read_json(util.join_path(tdir, string.format("meta-code_simple-r%d.json", rnd)))
  local m_code = m_complex or m_simple
  if m_code and m_code.status == "done" and tonumber(m_code.duration_seconds) then
    out.code_dur = tonumber(m_code.duration_seconds)
  end

  local test_path = util.join_path(tdir, string.format("test-%d.log", rnd))
  if util.file_exists(test_path) then
    local raw_test = util.tail_text(util.read_file(test_path) or "", 1200)
    -- Grab the last `<N> passed` summary if present
    local last_passed = nil
    for p in raw_test:gmatch("(%d+%s+passed)") do last_passed = p end
    out.test_summary = last_passed or "已运行"
  end

  local rev_path = util.join_path(tdir, string.format("review-%d.json", rnd))
  if util.file_exists(rev_path) then
    local rev = util.read_json(rev_path)
    if type(rev) == "table" then
      local findings = rev.findings or {}
      out.review_verdict = rev.verdict
      out.review_count = #findings
      local blockers = 0
      local majors = 0
      local first_issue = nil
      for _, f in ipairs(findings) do
        if f.severity == "blocker" then blockers = blockers + 1
        elseif f.severity == "major" then majors = majors + 1 end
        if not first_issue and type(f.issue) == "string" then
          first_issue = string.format("[%s] %s", tostring(f.severity or "issue"), f.issue)
        end
      end
      out.review_blockers = blockers
      out.review_majors = majors
      out.review_top_issue = first_issue
    end
  end

  local tri_path = util.join_path(tdir, string.format("triage-%d.json", rnd))
  if util.file_exists(tri_path) then
    local tri = util.read_json(tri_path)
    if type(tri) == "table" then
      out.triage_action = tri.overall_action
    end
  end

  return out
end

local function resolve_coder_label(cfg, st, t)
  if t.override then return tostring(t.override) end
  if t.profile and t.profile ~= "" then return tostring(t.profile) end
  local rname = (t.complexity == "complex") and "code_complex" or "code_simple"
  if st.overrides and st.overrides[rname] then return tostring(st.overrides[rname]) end
  if cfg and cfg.roles and cfg.roles[rname] and cfg.roles[rname].profile then
    return tostring(cfg.roles[rname].profile)
  end
  return rname
end

local function resolve_profile_detail(cfg, prof_name)
  local p = cfg and cfg.profiles and cfg.profiles[prof_name]
  if p then
    local eff = (p.effort and p.effort ~= "") and ("/" .. tostring(p.effort)) or ""
    return string.format("%s (%s/%s%s)", prof_name, tostring(p.tool), tostring(p.model), eff)
  end
  return tostring(prof_name or "-")
end

-- Compute 4-step pipeline (`①写码 ②测试 ③审查 ④合回`) + current agent + concrete action description for a task.
local function build_task_view(cfg, rdir, st, tid, t, arec, opts, wt_cache)
  local now_ep = opts.now_epoch or os.time()
  local inspect_wt = (opts.inspect_worktrees ~= false)
  local rnd = tonumber((arec and arec.round) or t.round) or 0
  local base_max_r = (cfg and cfg.settings and tonumber(cfg.settings.max_rounds)) or 3
  local ov_max_r = tonumber(t.max_rounds_override) or 0
  local max_r = (ov_max_r > base_max_r) and ov_max_r or base_max_r
  local is_locked_round = (type(t.locked_convergence) == "table" and t.locked_convergence.active == true)
    and (rnd >= (tonumber(t.locked_convergence.target_round) or 4))
  local art = (opts.inspect_artifacts ~= false) and inspect_task_artifacts(rdir, tid, math.max(1, rnd)) or {}
  local coder_prof = resolve_coder_label(cfg, st, t)
  local rev_prof = (st.overrides and st.overrides.review) or (cfg and cfg.roles and cfg.roles.review and cfg.roles.review.profile) or "codex_astra"
  local arb_prof = (st.overrides and st.overrides.review_arbiter) or (cfg and cfg.roles and cfg.roles.review_arbiter and cfg.roles.review_arbiter.profile) or "claude_fable"
  local cond_prof = (st.overrides and st.overrides.triage) or (st.overrides and st.overrides.discuss) or (cfg and cfg.roles and cfg.roles.triage and cfg.roles.triage.profile) or "claude_opus"

  local raw_status = t.status or "pending"
  if arec then
    if arec.phase == "code" then raw_status = "working"
    elseif arec.phase == "review" then raw_status = "reviewing"
    elseif arec.phase == "triage" then raw_status = "triaging"
    elseif arec.phase == "review_arbiter" then raw_status = "arbitrating"
    end
  end
  if t.waiting_human then raw_status = "waiting" end

  local wt_info = nil
  if inspect_wt and t.worktree_dir and (raw_status == "working" or raw_status == "verifying" or raw_status == "testing" or raw_status == "reviewing" or raw_status == "triaging" or raw_status == "arbitrating" or raw_status == "waiting" or raw_status == "awaiting_conductor") then
    wt_info = inspect_worktree(t.worktree_dir, wt_cache)
  end
  local owns_cnt = #(t.owns or {})

  local step_bar = "[□□□□] 0/4"
  local status_short = "等待派发"
  local color = "dim"
  local agent_now = coder_prof .. " (待派发)"
  local elapsed_txt = "-"
  local doing_what = ""

  if arec and arec.started_epoch then
    elapsed_txt = fmt_duration(now_ep - arec.started_epoch)
  elseif art.code_dur then
    elapsed_txt = fmt_duration(art.code_dur)
  end

  if raw_status == "done" then
    step_bar = "[■■■■] 4/4"
    status_short = "✓ 已合回"
    color = "bgreen"
    agent_now = coder_prof .. "→" .. rev_prof
    local sha_short = t.merged_sha and tostring(t.merged_sha):sub(1, 8) or "branch"
    local parts = { "写码:" .. coder_prof }
    if art.code_dur then parts[#parts + 1] = "(" .. fmt_duration(art.code_dur) .. ")" end
    if art.test_summary then parts[#parts + 1] = "→ 测试:" .. art.test_summary end
    if art.review_count ~= nil then
      parts[#parts + 1] = string.format("→ 审查:%s(%d问题)", rev_prof, art.review_count)
    end
    parts[#parts + 1] = "→ 已合入 " .. sha_short
    doing_what = table.concat(parts, " ")

  elseif raw_status == "skipped" then
    step_bar = "[----] 跳过"
    status_short = "- 已跳过"
    color = "dim"
    agent_now = "-"
    doing_what = "已跳过该子任务"

  elseif raw_status == "waiting" then
    step_bar = "[■■■!]等人"
    status_short = "! 等你拍板"
    color = "yellow"
    agent_now = "等你决策 (" .. tostring(t.waiting_kind or "gate") .. ")"
    doing_what = "暂停原因: " .. tostring(t.waiting_reason or "需要人工处理 (终端输 wf → Resolve Waiting Gate)")

  elseif raw_status == "awaiting_conductor" then
    step_bar = "[■■⏸□]暂存"
    status_short = "⏸ 等指挥额度"
    color = "yellow"
    agent_now = cond_prof .. " (待恢复)"
    doing_what = "子任务代码与测试已就绪，正等待指挥额度恢复后继续 " .. tostring(t.awaiting_step or "裁决")

  elseif raw_status == "working" then
    step_bar = "[■□□□] 1/4"
    status_short = is_locked_round and "● 锁定返工" or "● 写代码中"
    color = "bcyan"
    local p_name = (arec and arec.profile_name) or coder_prof
    agent_now = p_name
    local file_note = string.format("目标 %d 文件", owns_cnt)
    if wt_info then
      if wt_info.count > 0 then
        local preview = table.concat({ wt_info.basenames[1], wt_info.basenames[2] }, ", ")
        if wt_info.count > 2 then preview = preview .. " 等" end
        file_note = string.format("已改 %d/%d 文件 (%s)", wt_info.count, owns_cnt, preview)
      else
        file_note = string.format("正在阅读代码与规划修改 (目标 %d 文件)", owns_cnt)
      end
    end
    local live_act = (opts.inspect_artifacts ~= false and arec and arec.log_path)
      and stream_view.latest_action_from_log(arec.log_path, t.worktree_dir)
      or nil
    if live_act then
      doing_what = string.format("%s · %s · %s", resolve_profile_detail(cfg, p_name), live_act, file_note)
    else
      doing_what = string.format("%s 正在独立 worktree 编码自测 · %s", resolve_profile_detail(cfg, p_name), file_note)
    end

  elseif raw_status == "verifying" or raw_status == "testing" then
    step_bar = "[■■□□] 2/4"
    status_short = "● 跑测试中"
    color = "cyan"
    agent_now = "wf_daemon(编排器)"
    local changed_n = wt_info and (tostring(wt_info.count) .. " 个改动文件") or "工作区改动"
    doing_what = string.format("写码已完成(%s)，编排器正在对 %s 执行确定性 accept_cmd 测试门禁", coder_prof, changed_n)

  elseif raw_status == "reviewing" then
    step_bar = "[■■■□] 3/4"
    status_short = is_locked_round and "● 锁定核销" or "● 独立审查"
    color = "blue"
    local p_name = (arec and arec.profile_name) or ((is_locked_round and t.locked_convergence and t.locked_convergence.review_mode == "arbiter_takeover") and arb_prof or rev_prof)
    agent_now = p_name
    local test_ok = art.test_summary and ("测试已过(" .. art.test_summary .. ") · ") or "测试已通过 · "
    local fcnt = wt_info and (tostring(wt_info.count) .. " 个改动文件") or "补丁 diff"
    local mode_tag = is_locked_round and "按总审锁定核销清单审查 " or "正在全新只读会话中审查 "
    doing_what = string.format("%s%s %s%s", test_ok, resolve_profile_detail(cfg, p_name), mode_tag, fcnt)

  elseif raw_status == "arbitrating" then
    step_bar = "[■■■●]仲裁"
    status_short = "● 独立总审"
    color = "bcyan"
    local p_name = (arec and arec.profile_name) or arb_prof
    agent_now = p_name
    local rev_cnt = art.review_count and (tostring(art.review_count) .. " 条审查意见") or "第 3 轮审查结果"
    doing_what = string.format("%s 正在零记忆审判 %s 是否扩散并制定第 %d 轮锁定核销方案", resolve_profile_detail(cfg, p_name), rev_cnt, math.max(3, rnd) + 1)

  elseif raw_status == "triaging" then
    step_bar = "[■■■●] 4/4"
    status_short = "● 指挥裁决"
    color = "yellow"
    local p_name = (arec and arec.profile_name) or cond_prof
    agent_now = p_name
    local rev_note = ""
    if art.review_count ~= nil then
      local sev_parts = {}
      if (art.review_blockers or 0) > 0 then sev_parts[#sev_parts + 1] = art.review_blockers .. " blocker" end
      if (art.review_majors or 0) > 0 then sev_parts[#sev_parts + 1] = art.review_majors .. " major" end
      local sev_str = (#sev_parts > 0) and (" (" .. table.concat(sev_parts, ", ") .. ")") or ""
      rev_note = string.format("审查检出 %d 条意见%s", art.review_count, sev_str)
      if art.review_top_issue then
        rev_note = rev_note .. ": " .. art.review_top_issue
      end
    else
      rev_note = "正在核对独立审查意见"
    end
    doing_what = string.format("%s 正在裁决(修/驳回/改需求) · %s", resolve_profile_detail(cfg, p_name), rev_note)

  else
    -- pending
    if st.cloned ~= true and (st.stage == "plan" or st.stage == "plan_review" or st.stage == "plan_reviewed") then
      status_short = (st.stage == "plan_review") and "○ 等 PR 评审" or "○ 待你批开工"
      doing_what = string.format(
        "预设难度 %s → %s（涉及 %d 文件），待 PR 独立评审与你确认开工后派发",
        tostring(t.complexity or "-"),
        resolve_profile_detail(cfg, coder_prof),
        owns_cnt
      )
    else
      local unmet = {}
      for _, dep in ipairs(t.depends_on or {}) do
        local dt = st.tasks and st.tasks[dep]
        if not dt or dt.status ~= "done" then unmet[#unmet + 1] = dep end
      end
      if #unmet > 0 then
        status_short = "○ 等 " .. table.concat(unmet, ",")
        doing_what = string.format("等待前置任务 %s 合回后，由 %s 修改 %d 个文件", table.concat(unmet, ","), resolve_profile_detail(cfg, coder_prof), owns_cnt)
      else
        status_short = "○ 待派发"
        doing_what = string.format("已就绪，即将分配 worktree 由 %s 执行", resolve_profile_detail(cfg, coder_prof))
      end
    end
  end

  local round_txt = rnd > 0 and string.format("r%d/%d", rnd, max_r) or "-"

  return {
    id = tid,
    title = tostring(t.title or ""),
    raw_status = raw_status,
    is_active = (arec ~= nil) or (raw_status == "verifying" or raw_status == "testing"),
    step_bar = step_bar,
    status_short = status_short,
    color = color,
    agent_now = agent_now,
    round_txt = round_txt,
    elapsed_txt = elapsed_txt,
    doing_what = doing_what,
  }
end

-- Build a formal pipeline row `PR` for pre-dispatch Plan & Complexity Review (`plan_review`),
-- so `wf review-plan` appears on the Progress Board with the exact same live spotlight, timer,
-- status bar, and action stream as formal coding subtasks `T1..Tn`!
local function build_plan_review_view(cfg, _rdir, st, pr_arec, opts)
  local has_pr = (pr_arec ~= nil)
    or (st.stage == "plan" or st.stage == "plan_review" or st.stage == "plan_reviewed")
    or (st.waiting_role == "plan_review")
    or (type(st.plan_review) == "table")
  if not has_pr then return nil end

  local now_ep = opts.now_epoch or os.time()
  local rev_prof = (st.overrides and st.overrides.plan_review)
    or (cfg and cfg.roles and cfg.roles.plan_review and cfg.roles.plan_review.profile)
    or "claude_fable"
  local pr_info = type(st.plan_review) == "table" and st.plan_review or nil
  local rnd = tonumber((pr_arec and pr_arec.round) or (pr_info and pr_info.round) or st.plan_review_round) or 0
  local round_txt = rnd > 0 and ("r" .. tostring(rnd)) or "-"
  local task_cnt = #(st.task_order or {})

  local step_bar = "[□□□□]待审"
  local status_short = "○ 待方案评审"
  local color = "dim"
  local agent_now = rev_prof .. " (待启动)"
  local elapsed_txt = "-"
  local doing_what = string.format("已拆解 %d 个子任务，等待启动 %s 全新零记忆评审", task_cnt, resolve_profile_detail(cfg, rev_prof))
  local is_active = false

  if pr_arec then
    is_active = true
    step_bar = "[■■□□]评审"
    status_short = "● 方案评审中"
    color = "bcyan"
    local p_name = pr_arec.profile_name or rev_prof
    agent_now = p_name
    if pr_arec.started_epoch then
      elapsed_txt = fmt_duration(now_ep - pr_arec.started_epoch)
    end
    local live_act = (opts.inspect_artifacts ~= false and pr_arec.log_path)
      and stream_view.latest_action_from_log(pr_arec.log_path, st.origin_repo)
      or nil
    if live_act then
      doing_what = string.format("%s (零记忆) · %s · 核查 %d 个子任务难度评级", resolve_profile_detail(cfg, p_name), live_act, task_cnt)
    else
      doing_what = string.format("%s 正在全新零记忆只读会话中核查 Spec、拆解边界与 %d 个任务难度评级", resolve_profile_detail(cfg, p_name), task_cnt)
    end
  elseif st.waiting_human and st.waiting_role == "plan_review" then
    step_bar = "[■!□□]卡停"
    status_short = (st.waiting_kind == "quota") and "! 额度已卡停" or "! 评审暂停"
    color = "yellow"
    agent_now = "等你决策 (" .. tostring(st.waiting_kind or "quota") .. ")"
    if tonumber(st.last_plan_review_duration) then
      elapsed_txt = fmt_duration(st.last_plan_review_duration)
    end
    doing_what = "暂停原因: " .. tostring(st.waiting_reason or "方案评审已卡停，等待人工拍板")
  elseif pr_info then
    agent_now = tostring(pr_info.profile or rev_prof)
    if tonumber(pr_info.duration_seconds) then
      elapsed_txt = fmt_duration(pr_info.duration_seconds)
    end
    if st.stage == "plan_reviewed" or st.waiting_kind == "plan_approval" then
      step_bar = "[■■■!]待批"
      status_short = "! 等你批开工"
      color = "yellow"
      doing_what = string.format(
        "结论=%s (%d 条意见, 难度异议 %d 项) · 请结合评审与拆解方案在上方 Discuss 拍板是否开工",
        tostring(pr_info.verdict or "-"),
        tonumber(pr_info.findings_count) or 0,
        tonumber(pr_info.complexity_mismatch_count) or 0
      )
    else
      step_bar = "[■■■■]完成"
      status_short = "✓ 已审并批准"
      color = "bgreen"
      doing_what = string.format(
        "独立评审通过 (%s · %d 条意见) 并经你批准正式开工",
        tostring(pr_info.verdict or "approve"),
        tonumber(pr_info.findings_count) or 0
      )
    end
  end

  return {
    id = "PR",
    title = "开工前方案、任务拆解与难度评级评审",
    raw_status = is_active and "plan_review" or (pr_info and "done" or "pending"),
    is_active = is_active,
    step_bar = step_bar,
    status_short = status_short,
    color = color,
    agent_now = agent_now,
    round_txt = round_txt,
    elapsed_txt = elapsed_txt,
    doing_what = doing_what,
  }
end

local function box_row(inner_text, inner_w, border_color)
  local vis_w = M.display_width(inner_text)
  local pad = ""
  if vis_w < inner_w then
    pad = string.rep(" ", inner_w - vis_w)
  end
  local lbar = paint("│ ", border_color or "dim")
  local rbar = paint(" │", border_color or "dim")
  return lbar .. inner_text .. pad .. rbar
end

local function box_hline(left_ch, right_ch, title_plain, total_cols, border_color, title_color)
  local inner_span = math.max(4, total_cols - 2)
  if not title_plain or title_plain == "" then
    return paint(left_ch .. string.rep("─", inner_span) .. right_ch, border_color or "dim")
  end
  local t = " " .. M.clip_plain(title_plain, math.max(2, inner_span - 4)) .. " "
  local tw = M.display_width(t)
  local rem = math.max(0, inner_span - 1 - tw)
  return paint(left_ch .. "─", border_color or "dim")
    .. paint(t, title_color or border_color or "dim")
    .. paint(string.rep("─", rem) .. right_ch, border_color or "dim")
end

-- Render a workflow run as a responsive ANSI bordered box ("进度框框").
-- Never exceeds `opts.columns` cells (supports narrow 40-col iPhone AND wide 186-col desktop!).
function M.render_run_box(cfg, rdir, st, opts)
  opts = opts or {}
  local cols = math.max(34, tonumber(opts.columns) or 110)
  local rows_limit = math.max(8, tonumber(opts.rows) or 18)
  local inner_w = cols - 4
  local compact = (cols < 92)
  local now_ep = opts.now_epoch or os.time()
  local clock_str = opts.clock or os.date("%H:%M:%S", now_ep)
  local interval = tonumber(opts.interval) or 2
  local wt_cache = {}

  local has_alert = st.waiting_human or st.conductor_paused or st.freeze_dispatch
  local border_col = has_alert and "yellow" or (st.stage == "done" and "green" or "dim")

  local task_order = st.task_order or {}
  local stats = dag.completion_stats(st)
  local total_tasks = stats.total
  local done_tasks = stats.done
  local skipped_tasks = stats.skipped
  local active_by_task = {}
  local pr_active_rec = nil
  local loose_runs = {}
  for _, rec in pairs(st.active_runs or {}) do
    if rec.role == "plan_review" or rec.phase == "plan_review" then
      pr_active_rec = rec
    elseif rec.task_id and rec.task_id ~= "" then
      active_by_task[rec.task_id] = rec
    else
      loose_runs[#loose_runs + 1] = rec
    end
  end

  local conductor_prof = (st.overrides and st.overrides.discuss)
    or (cfg and cfg.roles and cfg.roles.discuss and cfg.roles.discuss.profile)
    or "claude_opus"
  local stage_txt = STAGE_LABELS[st.stage] or tostring(st.stage or "-")
  local pbar = make_progress_bar(done_tasks, total_tasks, compact and 6 or 10)
  if skipped_tasks > 0 then
    pbar = pbar .. string.format(" 跳过:%d", skipped_tasks)
  end

  local top_title = compact
    and string.format("看板 · %s · %s", tostring(st.work or st.run_id or ""), clock_str)
    or string.format("进度看板 · %s · %s · 每 %ds 刷新", tostring(st.run_id or ""), clock_str, interval)

  local header_lines = {
    box_hline("┌", "┐", top_title, cols, border_col, has_alert and "yellow" or "bcyan"),
  }

  if compact then
    local s1 = string.format("%s  %s  指挥:%s", stage_txt, pbar, conductor_prof)
    header_lines[#header_lines + 1] = box_row(paint(M.clip_plain(s1, inner_w), st.stage == "done" and "bgreen" or "bold"), inner_w, border_col)
  else
    local branch_txt = st.is_git == false and "纯讨论" or tostring(st.branch or "-")
    local s1 = string.format(
      "总进度: %s   当前阶段: %s   分支: %s   指挥: %s   模型调用: %d 次",
      pbar,
      stage_txt,
      branch_txt,
      resolve_profile_detail(cfg, conductor_prof),
      tonumber(st.total_invocations) or 0
    )
    header_lines[#header_lines + 1] = box_row(paint(M.clip_plain(s1, inner_w), st.stage == "done" and "bgreen" or "bold"), inner_w, border_col)
  end

  -- Alert / Gate / Completion banner
  if st.stage == "done" then
    local msg = skipped_tasks > 0
      and string.format("✓ 部分交付已完成（完成 %d，跳过 %d）并推回原仓库分支 %s（完整验收汇报见上方 Discuss 对话框底部）", done_tasks, skipped_tasks, tostring(st.branch or "-"))
      or string.format("✓ 项目已全部完成并推回原仓库分支 %s（完整验收汇报见上方 Discuss 对话框底部）", tostring(st.branch or "-"))
    header_lines[#header_lines + 1] = box_row(paint(M.clip_plain(msg, inner_w), "bgreen"), inner_w, border_col)
  elseif st.conductor_paused then
    local msg = "⏸ 指挥超额暂停(已锁切换): " .. tostring(st.freeze_reason or "")
    for _, wl in ipairs(M.wrap_plain(msg, inner_w, 2)) do
      header_lines[#header_lines + 1] = box_row(paint(wl, "yellow"), inner_w, border_col)
    end
  elseif st.waiting_human then
    local msg = string.format("⚠ 等你拍板 [%s]: 指挥正在上方 Discuss 向你请示具体方案，直接回复指挥即可 ｜ 摘要: %s", tostring(st.waiting_kind or "gate"), tostring(st.waiting_reason or ""))
    for _, wl in ipairs(M.wrap_plain(msg, inner_w, 2)) do
      header_lines[#header_lines + 1] = box_row(paint(wl, "yellow"), inner_w, border_col)
    end
  elseif st.freeze_dispatch then
    local msg = "❄ 派发冻结: " .. tostring(st.freeze_reason or "CR 变更处理中")
    header_lines[#header_lines + 1] = box_row(paint(M.clip_plain(msg, inner_w), "yellow"), inner_w, border_col)
  end

  -- Build pre-dispatch `PR` row + per-task `T1..Tn` views
  local tviews = {}
  local active_summaries = {}
  local pr_view = build_plan_review_view(cfg, rdir, st, pr_active_rec, opts)
  if pr_view then
    tviews[#tviews + 1] = pr_view
    if pr_view.is_active then
      active_summaries[#active_summaries + 1] = string.format(
        "▶ %s [%s · %s] %s",
        pr_view.id,
        pr_view.status_short:gsub("^●%s*", ""),
        pr_view.elapsed_txt,
        pr_view.doing_what
      )
    end
  end
  for _, tid in ipairs(task_order) do
    local tv = build_task_view(cfg, rdir, st, tid, st.tasks[tid] or {}, active_by_task[tid], opts, wt_cache)
    tviews[#tviews + 1] = tv
    if tv.is_active then
      active_summaries[#active_summaries + 1] = string.format(
        "▶ %s [%s · %s] %s",
        tv.id,
        tv.status_short:gsub("^●%s*", ""),
        tv.elapsed_txt,
        tv.doing_what
      )
    end
  end
  for _, lrec in ipairs(loose_runs) do
    local dur = lrec.started_epoch and fmt_duration(now_ep - lrec.started_epoch) or "-"
    local p_name = tostring(lrec.profile_name or lrec.model or "-")
    active_summaries[#active_summaries + 1] = string.format(
      "▶ [Stage 7 汇总 · %s] %s 正在汇总各任务结果生成 03-summary.md",
      dur,
      resolve_profile_detail(cfg, p_name)
    )
  end

  -- Live "正在干活的 Agent" spotlight section so the user sees IMMEDIATELY who is doing what!
  if #active_summaries > 0 then
    header_lines[#header_lines + 1] = box_hline("├", "┤", "当前活跃 Agent 与实时动作", cols, border_col, "bcyan")
    for _, asum in ipairs(active_summaries) do
      local wrapped = M.wrap_plain(asum, inner_w, compact and 2 or 1)
      for idx, wl in ipairs(wrapped) do
        local prefix_pad = (idx > 1) and "  " or ""
        local line_txt = (idx > 1) and M.clip_plain(prefix_pad .. wl, inner_w) or wl
        header_lines[#header_lines + 1] = box_row(paint(line_txt, "bcyan"), inner_w, border_col)
      end
    end
  elseif st.stage == "discuss" then
    header_lines[#header_lines + 1] = box_hline("├", "┤", "当前活跃 Agent", cols, border_col, "bcyan")
    local dmsg = string.format("▶ 指挥 %s 正在上方 Discuss 窗格与你讨论需求（定稿拆解后先走独立方案评审，再由你拍板开工）", resolve_profile_detail(cfg, conductor_prof))
    for _, wl in ipairs(M.wrap_plain(dmsg, inner_w, 2)) do
      header_lines[#header_lines + 1] = box_row(paint(wl, "cyan"), inner_w, border_col)
    end
  end

  -- Task matrix / cards (renders whenever `PR` or `T1..Tn` rows exist)
  local body_lines = {}
  if #tviews > 0 then
    header_lines[#header_lines + 1] = box_hline("├", "┤", compact and "任务与评审进度" or "任务流水线 (PR 方案评审 + 子任务 ①写码 → ②测试 → ③审查 → ④合回)", cols, border_col, "dim")
    if compact then
      for _, tv in ipairs(tviews) do
        local line1 = string.format("%s %s %s %s %s", tv.id, tv.step_bar, tv.status_short, tv.agent_now, tv.elapsed_txt ~= "-" and tv.elapsed_txt or "")
        local line2 = "  " .. (tv.is_active and tv.doing_what or tv.title)
        body_lines[#body_lines + 1] = box_row(paint(M.clip_plain(line1, inner_w), tv.color), inner_w, border_col)
        body_lines[#body_lines + 1] = box_row(paint(M.clip_plain(line2, inner_w), tv.is_active and "cyan" or "dim"), inner_w, border_col)
      end
    else
      -- Wide desktop table: ID(4) STEP(10) STATUS(13) AGENT(20) ROUND(5) TIME(7) + 6*2 spaces(12) = 71, rest for DETAIL + TITLE
      local w_id, w_sp, w_st, w_ag, w_rd, w_tm = 4, 10, 13, 20, 5, 7
      local fixed_w = w_id + w_sp + w_st + w_ag + w_rd + w_tm + 12
      local w_rest = math.max(12, inner_w - fixed_w)

      local col_hdr = table.concat({
        M.pad_plain("任务", w_id),
        M.pad_plain("4步进度", w_sp),
        M.pad_plain("当前状态", w_st),
        M.pad_plain("负责 Agent", w_ag),
        M.pad_plain("轮次", w_rd),
        M.pad_plain("耗时", w_tm),
        M.pad_plain("任务内容 / 分工进展明细", w_rest),
      }, "  ")
      header_lines[#header_lines + 1] = box_row(paint(M.clip_plain(col_hdr, inner_w), "dim"), inner_w, border_col)

      for _, tv in ipairs(tviews) do
        local detail = string.format("%s ｜ %s", tv.title, tv.doing_what)
        local row_plain = table.concat({
          M.pad_plain(tv.id, w_id),
          M.pad_plain(tv.step_bar, w_sp),
          M.pad_plain(tv.status_short, w_st),
          M.pad_plain(tv.agent_now, w_ag),
          M.pad_plain(tv.round_txt, w_rd),
          M.pad_plain(tv.elapsed_txt, w_tm),
          M.pad_plain(detail, w_rest),
        }, "  ")
        body_lines[#body_lines + 1] = box_row(paint(M.clip_plain(row_plain, inner_w), tv.color), inner_w, border_col)
      end
    end
  end

  local footer_lines = {}
  local evs = st.events or {}
  if #evs > 0 and not compact then
    local last_ev = evs[#evs]
    local hhmmss = tostring(last_ev.at or ""):match("T(%d%d:%d%d:%d%d)") or tostring(last_ev.at or "")
    local ev_plain = string.format("最近事件 %s [%s] %s", hhmmss, tostring(last_ev.kind or ""), tostring(last_ev.msg or ""))
    footer_lines[#footer_lines + 1] = box_hline("├", "┤", nil, cols, border_col)
    footer_lines[#footer_lines + 1] = box_row(paint(M.clip_plain(ev_plain, inner_w), "dim"), inner_w, border_col)
  end
  footer_lines[#footer_lines + 1] = box_hline("└", "┘", nil, cols, border_col)

  -- Fit within rows_limit so top header + active agent spotlight NEVER scroll off screen
  local max_body = rows_limit - #header_lines - #footer_lines
  if max_body < 1 and #footer_lines > 1 then
    footer_lines = { box_hline("└", "┘", nil, cols, border_col) }
    max_body = rows_limit - #header_lines - 1
  end

  local out = {}
  for _, l in ipairs(header_lines) do out[#out + 1] = l end
  if max_body >= #body_lines then
    for _, l in ipairs(body_lines) do out[#out + 1] = l end
  elseif max_body >= 1 then
    local keep = math.max(1, max_body - 1)
    for i = 1, keep do out[#out + 1] = body_lines[i] end
    local more = string.format("… 其余 %d 行已折叠（拉高看板分屏可展开全部）", #body_lines - keep)
    out[#out + 1] = box_row(paint(M.clip_plain(more, inner_w), "yellow"), inner_w, border_col)
  end
  for _, l in ipairs(footer_lines) do out[#out + 1] = l end
  return out
end

function M.board_record_path(rdir)
  return util.join_path(rdir, "board.json")
end

local function is_board_block_label(lbl)
  if type(lbl) ~= "string" or lbl == "" then return false end
  local low = lbl:lower()
  return util.ends_with(low, " : board") or util.ends_with(low, ":board") or low == "wf:board"
end

local function is_discuss_block_label(lbl)
  if type(lbl) ~= "string" or lbl == "" then return false end
  local low = lbl:lower()
  return util.ends_with(low, " : discuss")
    or util.ends_with(low, ":discuss")
    or util.ends_with(low, " : discuss:old")
    or util.ends_with(low, ":discuss:old")
    or low == "wf:discuss"
end

function M.find_live_board_block(rdir, st)
  if not st or not st.session_id or st.session_id == "" then return nil end
  local blocks = rexc.list_blocks(st.session_id)
  if not blocks then return nil end
  local by_id = {}
  for _, b in ipairs(blocks) do
    if b.block_id then by_id[b.block_id] = b end
  end

  local rec_path = M.board_record_path(rdir)
  if util.file_exists(rec_path) then
    local rec = util.read_json(rec_path)
    if rec and rec.block_id and by_id[rec.block_id] then
      return by_id[rec.block_id]
    end
  end

  local target_lbl = tostring(st.work or "") .. " : board"
  for _, b in ipairs(blocks) do
    if b.label == target_lbl then
      return b
    end
  end
  return nil
end

-- Identify stale panes in `st.session_id` that should be closed before opening/reusing the current run's board:
--   1. Any board pane in the SAME window as the target Discuss/anchor window (never stack two boards in one window).
--   2. Any board pane in the same session NOT owned by another currently active run in a different window.
--   3. Any leftover worker/review/triage/summary/escalate blocks (placed OR detached) from completed/aborted
--      previous runs in `st.session_id` (while strictly preserving Discuss panes and active runs).
function M.find_stale_board_blocks(cfg, rdir, st, opts)
  opts = opts or {}
  if not st or not st.session_id or st.session_id == "" then return {} end
  local blocks = opts.blocks or rexc.list_blocks(st.session_id)
  if not blocks then return {} end

  local by_id = {}
  for _, b in ipairs(blocks) do
    if b.block_id then by_id[b.block_id] = b end
  end

  local anchor_id = opts.anchor_block_id or st.discuss_block_id
  local target_window_id = opts.target_window_id
    or (anchor_id and by_id[anchor_id] and by_id[anchor_id].window_id)
    or st.discuss_window_id
  local keep_block_id = opts.keep_block_id
  local norm_rdir = rdir and util.normalize_path(rdir) or ""

  local known_board_ids = {}
  local active_other_boards = {}
  local active_protected_ids = {}
  local active_work_prefixes = {}
  local superseded_work_prefixes = {}
  local superseded_block_ids = {}
  local other_discuss_windows = {}

  for _, b in ipairs(blocks) do
    if b.window_id and b.window_id ~= target_window_id and is_discuss_block_label(tostring(b.label or "")) then
      other_discuss_windows[b.window_id] = true
    end
  end

  if anchor_id then active_protected_ids[anchor_id] = true end
  if st.discuss_block_id then active_protected_ids[st.discuss_block_id] = true end
  if keep_block_id then active_protected_ids[keep_block_id] = true end
  if st.work and st.work ~= "" and st.stage ~= "done" and st.stage ~= "aborted" then
    active_work_prefixes[#active_work_prefixes + 1] = tostring(st.work) .. " : "
  end
  for _, rec in pairs(st.active_runs or {}) do
    if rec and rec.block_id then active_protected_ids[rec.block_id] = true end
  end
  for _, tid in ipairs(st.task_order or {}) do
    local t = st.tasks and st.tasks[tid]
    if t and t.escalated_block_id then active_protected_ids[t.escalated_block_id] = true end
  end

  if cfg then
    local ok_runs, runs = pcall(state.list_runs, cfg)
    if ok_runs and type(runs) == "table" then
      for _, entry in ipairs(runs) do
        local ost = entry.state
        local ordir = entry.rdir and util.normalize_path(entry.rdir) or ""
        if ost and ost.session_id == st.session_id then
          if ost.discuss_block_id then active_protected_ids[ost.discuss_block_id] = true end
          local rec = util.read_json(M.board_record_path(entry.rdir))
          local obid = rec and rec.block_id or nil
          if obid and by_id[obid] then
            known_board_ids[obid] = true
          end
          local is_self = (norm_rdir ~= "" and ordir == norm_rdir)
          local is_active = (ost.stage ~= "done" and ost.stage ~= "aborted")
          if not is_self and is_active then
            if ost.work and ost.work ~= "" then
              active_work_prefixes[#active_work_prefixes + 1] = tostring(ost.work) .. " : "
            end
            for _, arec in pairs(ost.active_runs or {}) do
              if arec and arec.block_id then active_protected_ids[arec.block_id] = true end
            end
            for _, tid in ipairs(ost.task_order or {}) do
              local ot = ost.tasks and ost.tasks[tid]
              if ot and ot.escalated_block_id then active_protected_ids[ot.escalated_block_id] = true end
            end
            if obid and by_id[obid] and (not target_window_id or by_id[obid].window_id ~= target_window_id) then
              active_other_boards[obid] = true
            end
            local olbl = tostring(ost.work or "") .. " : board"
            for _, b in ipairs(blocks) do
              if b.block_id and b.label == olbl and (not target_window_id or b.window_id ~= target_window_id) then
                active_other_boards[b.block_id] = true
              end
            end
          elseif not is_self and not is_active then
            -- A finished/aborted run is superseded when:
            --   a) the new run is taking over the SAME Discuss block/window, OR
            --   b) the old run's Discuss block no longer exists, OR
            --   c) explicit `sweep_all_finished` was requested (e.g. during `wf cleanup`).
            local same_discuss = (anchor_id ~= nil and ost.discuss_block_id == anchor_id)
              or (target_window_id ~= nil and ost.discuss_window_id == target_window_id)
              or (ost.discuss_block_id == nil or by_id[ost.discuss_block_id] == nil)
              or (opts.sweep_all_finished == true)
            if same_discuss then
              if ost.work and ost.work ~= "" then
                superseded_work_prefixes[#superseded_work_prefixes + 1] = tostring(ost.work) .. " : "
              end
              if obid then superseded_block_ids[obid] = true end
              for _, tid in ipairs(ost.task_order or {}) do
                local ot = ost.tasks and ost.tasks[tid]
                if ot and ot.last_block_id then superseded_block_ids[ot.last_block_id] = true end
              end
            end
          end
        end
      end
    end
  end

  local function matches_any_prefix(lbl, prefixes)
    if type(lbl) ~= "string" or lbl == "" then return false end
    for _, p in ipairs(prefixes) do
      if util.starts_with(lbl, p) then return true end
    end
    return false
  end

  local stale = {}
  for _, b in ipairs(blocks) do
    local bid = b.block_id
    local lbl = tostring(b.label or "")
    if bid and not active_protected_ids[bid] and not is_discuss_block_label(lbl) then
      if is_board_block_label(lbl) or known_board_ids[bid] then
        local same_window = (target_window_id ~= nil and b.window_id == target_window_id)
        local orphaned_window = (not b.window_id) or (not other_discuss_windows[b.window_id])
        if same_window or superseded_block_ids[bid] or (not active_other_boards[bid] and orphaned_window) then
          stale[#stale + 1] = b
        end
      elseif superseded_block_ids[bid]
        or (matches_any_prefix(lbl, superseded_work_prefixes) and not matches_any_prefix(lbl, active_work_prefixes))
      then
        stale[#stale + 1] = b
      end
    end
  end
  return stale
end

function M.sweep_stale_run_blocks(cfg, rdir, st, opts)
  local stale = M.find_stale_board_blocks(cfg, rdir, st, opts)
  local closed = {}
  for _, sb in ipairs(stale) do
    if sb.block_id and pcall(rexc.close_block, st.session_id, sb.block_id) then
      closed[#closed + 1] = sb.block_id
    end
  end
  return closed
end

function M.effective_block_size(session_id, block_id)
  local out = { cols = 109, rows = 24, has_client = false }
  if not session_id or session_id == "" or not block_id or block_id == "" then
    return out
  end
  local ok_sz, sz = pcall(rexc.term_call, block_id, "size", {}, session_id)
  if not ok_sz or type(sz) ~= "table" then
    return out
  end
  -- Leave 1 column margin so VT100 pending-wrap + `\27[K` never erases the right border `┐/│/┘`
  -- and NEVER exceeds actual PTY width (e.g. 42 cols when iPhone client owns size!).
  if tonumber(sz.columns) and tonumber(sz.columns) > 20 then
    out.cols = tonumber(sz.columns) - 1
  end
  local min_rows = tonumber(sz.rows) or 24
  if type(sz.desired) == "table" and #sz.desired > 0 then
    for _, d in ipairs(sz.desired) do
      local dr = tonumber(d and d.rows)
      if dr and dr >= 5 then
        out.has_client = true
        if dr < min_rows then min_rows = dr end
      end
    end
  end
  if min_rows > 4 then out.rows = min_rows end
  return out
end

local function find_block_rect_height(node, target_bid)
  if type(node) ~= "table" or not target_bid then return nil end
  if node.block_id == target_bid and type(node.rect) == "table" and tonumber(node.rect[4]) then
    return tonumber(node.rect[4])
  end
  if type(node.split) == "table" then
    local h = find_block_rect_height(node.split.before, target_bid)
    if h then return h end
    return find_block_rect_height(node.split.after, target_bid)
  end
  return nil
end

local function estimate_window_total_rows(session_id, window_id, anchor_id, anchor_sz, blocks)
  if not anchor_sz or not anchor_sz.has_client then
    return 48
  end
  local ok_v, v = pcall(rexc.view, session_id)
  if ok_v and type(v) == "table" and type(v.windows) == "table" then
    for _, w in ipairs(v.windows) do
      if not window_id or w.window_id == window_id then
        local layout = w.layers and w.layers[1] and w.layers[1].layout
        local h = find_block_rect_height(layout, anchor_id)
        if h and h > 0.05 and h <= 1.0 then
          return math.floor((anchor_sz.rows / h) + 0.5)
        end
      end
    end
  end
  local total_rows = anchor_sz.rows
  local counted = { [anchor_id] = true }
  for _, b in ipairs(blocks or {}) do
    if b.block_id
      and not counted[b.block_id]
      and window_id
      and b.window_id == window_id
      and is_board_block_label(tostring(b.label or ""))
    then
      local bsz = M.effective_block_size(session_id, b.block_id)
      if bsz.has_client then
        total_rows = total_rows + bsz.rows
      end
      counted[b.block_id] = true
    end
  end
  return total_rows
end
-- Compute how many terminal rows the status board actually needs right now (unfolded + 1 safety row).
function M.desired_board_rows(cfg, rdir, st, opts)
  opts = opts or {}
  local cols = math.max(34, tonumber(opts.columns) or 109)
  local full_lines = M.render_run_box(cfg, rdir, st, {
    columns = cols,
    rows = 999,
    interval = tonumber(opts.interval) or 2,
    now_epoch = opts.now_epoch,
    clock = opts.clock,
    inspect_worktrees = (opts.inspect_worktrees == true),
    inspect_artifacts = (opts.inspect_artifacts ~= false),
  })
  local pad = tonumber(opts.padding_rows)
  if pad == nil then pad = 1 end
  local min_rows = math.max(5, tonumber(opts.min_board_rows) or 6)
  return math.max(min_rows, #full_lines + pad), full_lines
end

-- Convert desired board row height + total available window rows into a vertical split `ratio`
-- (fraction allocated to the TOP `Discuss` pane), clamping so `Board` fits snugly without wasting space
-- and `Discuss` always retains comfortable height.
function M.compute_board_split_ratio(want_board_rows, total_rows, opts)
  opts = opts or {}
  local total = math.max(18, tonumber(total_rows) or 48)
  local min_board = math.max(5, tonumber(opts.min_board_rows) or 6)
  local max_share = tonumber(opts.max_board_share) or 0.42
  local min_discuss = math.min(math.floor(total * 0.55), tonumber(opts.min_discuss_rows) or 12)
  local max_board = math.max(min_board, math.min(math.floor(total * max_share), total - min_discuss))
  local clamped_board = math.max(min_board, math.min(tonumber(want_board_rows) or min_board, max_board))
  -- Add +0.45 row bias so Rex's integer cell-row truncation never floors an 8-row target down to 7 rows.
  local board_frac = (clamped_board + 0.45) / total
  local before_ratio = 1.0 - board_frac
  if before_ratio < 0.55 then before_ratio = 0.55 end
  if before_ratio > 0.90 then before_ratio = 0.90 end
  -- Round to 4 decimal places for clean layout JSON
  before_ratio = math.floor(before_ratio * 10000 + 0.5) / 10000
  return before_ratio, clamped_board
end

function M.ensure_open(cfg, repo_root, rdir, st, opts)
  opts = opts or {}
  if not st or not st.session_id or st.session_id == "" then
    return nil, "missing session_id"
  end

  local session_alive = false
  local sres = rexc.list_sessions()
  for _, s in ipairs((sres and sres.sessions) or {}) do
    if s.session_id == st.session_id then session_alive = true; break end
  end
  if not session_alive then
    return nil, "session not alive: " .. tostring(st.session_id)
  end

  local blocks = rexc.list_blocks(st.session_id) or {}
  local by_id = {}
  for _, b in ipairs(blocks) do
    if b.block_id then by_id[b.block_id] = b end
  end

  local anchor_id = opts.anchor_block_id or st.discuss_block_id
  local anchor_block = anchor_id and by_id[anchor_id] or nil
  local anchor_ok = (anchor_block ~= nil)
  local target_window_id = opts.target_window_id
    or (anchor_block and anchor_block.window_id)
    or st.discuss_window_id

  local existing = M.find_live_board_block(rdir, st)
  local can_reuse = (existing ~= nil)
    and not opts.relocate
    and not opts.restart
    and (not target_window_id or existing.window_id == target_window_id)

  local closed_stale = {}
  local closed_set = {}
  local stale = M.find_stale_board_blocks(cfg, rdir, st, {
    blocks = blocks,
    anchor_block_id = anchor_id,
    target_window_id = target_window_id,
    keep_block_id = can_reuse and existing.block_id or nil,
  })

  -- Measure total available window rows BEFORE closing any old board split in `target_window_id`
  -- so dynamic split ratio matches the exact content height of the status board immediately!
  local split_ratio = tonumber(opts.ratio)
  local target_board_rows = nil
  if anchor_ok then
    local anchor_sz = M.effective_block_size(st.session_id, anchor_id)
    local total_rows = estimate_window_total_rows(st.session_id, target_window_id, anchor_id, anchor_sz, blocks)
    local want_rows = M.desired_board_rows(cfg, rdir, st, {
      columns = anchor_sz.cols,
      interval = opts.interval,
      inspect_worktrees = false,
    })
    local auto_ratio, clamped = M.compute_board_split_ratio(want_rows, total_rows)
    target_board_rows = clamped
    if not split_ratio or split_ratio <= 0 or split_ratio >= 1 then
      split_ratio = auto_ratio
    end
  end

  for _, sb in ipairs(stale) do
    local ok_c = pcall(rexc.close_block, st.session_id, sb.block_id)
    if ok_c then
      closed_stale[#closed_stale + 1] = sb.block_id
      closed_set[sb.block_id] = true
    end
  end

  if can_reuse then
    if anchor_ok and split_ratio then
      pcall(rexc.resize_pane, {
        session_id = st.session_id,
        direction = opts.direction or "vertical",
        before_block_id = anchor_id,
        after_block_id = existing.block_id,
        ratio = split_ratio,
      })
    end
    return {
      ok = true,
      reused = true,
      block_id = existing.block_id,
      window_id = existing.window_id,
      ratio = split_ratio,
      target_rows = target_board_rows,
      closed_stale_blocks = closed_stale,
    }
  end

  if existing and existing.block_id and not closed_set[existing.block_id] then
    pcall(rexc.close_block, st.session_id, existing.block_id)
    closed_stale[#closed_stale + 1] = existing.block_id
  end

  local rex_bin = (os.getenv("HOME") or "") .. "/.local/bin/rex"
  if not util.file_exists(rex_bin) then rex_bin = "rex" end
  local main_lua = util.join_path(repo_root, "lua", "main.lua")
  local interval = tostring(tonumber(opts.interval) or 2)

  local cmd = {
    "sh", "-c",
    'exec "$1" do -s "$2" "$3" cmd=board repo_root="$4" run_dir="$5" interval="$6" block_id="$REX_BLOCK"',
    "wf-board",
    rex_bin,
    st.session_id,
    main_lua,
    repo_root,
    rdir,
    interval,
  }

  local board_block_label = tostring(st.work) .. " : board"
  local board_win_label = tostring(st.work) .. " : Board"
  local cwd = (st.cloned and st.clone_dir) or st.origin_repo

  local pane, perr
  if anchor_ok then
    pane, perr = rexc.spawn_pane{
      session_id = st.session_id,
      kind = "split",
      anchor_block_id = anchor_id,
      direction = opts.direction or "vertical",
      side = opts.side or "after",
      ratio = split_ratio or 0.82,
      label = board_block_label,
      focus = opts.focus == true,
      command = cmd,
      cwd = cwd,
      keep_open = false,
    }
  else
    pane, perr = rexc.spawn_pane{
      session_id = st.session_id,
      kind = "window",
      window_label = board_win_label,
      label = board_block_label,
      focus = opts.focus == true,
      command = cmd,
      cwd = cwd,
      keep_open = false,
    }
  end
  if not pane then return nil, perr end

  util.write_json(M.board_record_path(rdir), {
    block_id = pane.block_id,
    window_id = pane.window_id or target_window_id,
    session_id = st.session_id,
    opened_at = util.now_iso(),
  }, true)

  return {
    ok = true,
    reused = false,
    block_id = pane.block_id,
    window_id = pane.window_id or target_window_id,
    ratio = split_ratio,
    target_rows = target_board_rows,
    closed_stale_blocks = closed_stale,
  }
end

local function osc777_clean(s)
  s = tostring(s or ""):gsub("[\r\n\t;\27\7]+", " ")
  return M.clip_plain(s, 90)
end

function M.watch(cfg, rdir, opts)
  opts = opts or {}
  local ok_dir, real_or_err = handoff.check_run_dir_in_cache_root(cfg, rdir)
  if not ok_dir then
    return nil, real_or_err
  end
  rdir = real_or_err
  local interval = math.max(1, tonumber(opts.interval) or 2)
  local block_id = (opts.block_id and opts.block_id ~= "") and opts.block_id or nil
  local max_ticks = tonumber(opts.max_ticks)

  io.write("\27[?25l\27[2J\27[H")
  io.flush()

  local tick_num = 0
  local prev_cols, prev_rows = nil, nil
  local last_desktop_sig = nil
  local last_fitted_want_rows = nil
  local last_fitted_has_client = false
  local last_fitted_compact = nil
  while true do
    tick_num = tick_num + 1
    local st = state.load(rdir)
    if not st then
      io.write("\27[?25h\n")
      io.flush()
      return { ok = true, reason = "state_removed" }
    end

    if block_id and st.session_id and not rexc.block_exists(block_id, st.session_id) then
      return { ok = true, reason = "block_closed" }
    end

    -- Mutual liveness watchdog: if `wf_daemon` ever died unexpectedly during active execution, auto-resurrect it!
    -- Enabled by default in production; disabled only when cfg.settings.board_auto_start_daemon == false.
    local allow_auto_start_daemon = not (cfg and cfg.settings and cfg.settings.board_auto_start_daemon == false)
    if allow_auto_start_daemon
      and (tick_num % 3 == 0)
      and cfg and cfg._repo_root
      and st.is_git ~= false
      and st.cloned == true
      and (st.stage == "dispatch" or st.stage == "working" or st.stage == "verify")
      and not st.waiting_human
      and not st.conductor_paused
    then
      pcall(handoff.ensure_daemon_alive, cfg._repo_root, rdir, st, cfg)
    end

    local cols, rows, has_client = 109, 16, false
    local dsz = nil
    if block_id and st.session_id then
      local bsz = M.effective_block_size(st.session_id, block_id)
      cols = bsz.cols
      rows = bsz.rows
      has_client = bsz.has_client
      if not has_client and st.discuss_block_id and st.discuss_block_id ~= "" then
        dsz = M.effective_block_size(st.session_id, st.discuss_block_id)
        if dsz.cols and dsz.cols > 80 then
          cols = dsz.cols
        end
      end
    end

    local want_rows, full_lines = M.desired_board_rows(cfg, rdir, st, {
      columns = cols,
      interval = interval,
      inspect_worktrees = true,
      inspect_artifacts = true,
    })

    -- Dynamically fit split height when content height changes, a GUI client first attaches,
    -- or wide/compact mode switches (never fights manual user dragging on steady ticks!).
    local compact_mode = (cols < 92)
    if opts.auto_resize ~= false
      and has_client
      and block_id
      and st.session_id
      and st.discuss_block_id
      and st.discuss_block_id ~= ""
      and (
        last_fitted_want_rows ~= want_rows
        or not last_fitted_has_client
        or (last_fitted_compact ~= nil and last_fitted_compact ~= compact_mode)
      )
    then
      dsz = dsz or M.effective_block_size(st.session_id, st.discuss_block_id)
      if dsz.has_client then
        local total_rows = dsz.rows + rows
        local target_ratio, clamped_rows = M.compute_board_split_ratio(want_rows, total_rows)
        if (rows < clamped_rows - 1) or (rows > clamped_rows + 1) then
          local rok = pcall(rexc.resize_pane, {
            session_id = st.session_id,
            direction = "vertical",
            before_block_id = st.discuss_block_id,
            after_block_id = block_id,
            ratio = target_ratio,
          })
          if rok then
            if rex.sleep then rex.sleep(0.05) end
            local refreshed = M.effective_block_size(st.session_id, block_id)
            cols = refreshed.cols
            rows = refreshed.rows
          end
        end
        last_fitted_want_rows = want_rows
        last_fitted_has_client = true
        last_fitted_compact = compact_mode
      end
    end

    local resized = (prev_cols ~= nil and (cols ~= prev_cols or rows ~= prev_rows))
    prev_cols, prev_rows = cols, rows

    local lines
    if #full_lines <= rows then
      lines = full_lines
    else
      lines = M.render_run_box(cfg, rdir, st, {
        columns = cols,
        rows = rows,
        interval = interval,
      })
    end

    local buf = { resized and "\27[2J\27[H" or "\27[H" }
    for idx, line in ipairs(lines) do
      if idx < #lines then
        buf[#buf + 1] = line .. "\27[K\n"
      else
        buf[#buf + 1] = line .. "\27[K"
      end
    end
    buf[#buf + 1] = "\27[J"

    -- Emit native Rex desktop / iOS push notification (OSC 777) on new waiting gates or completion!
    -- Preserves existing behavior by default; disabled only when cfg.settings.board_desktop_notifications == false.
    local allow_desktop_notify = not (cfg and cfg.settings and cfg.settings.board_desktop_notifications == false)
    local cur_sig = nil
    local n_title, n_body = nil, nil
    if allow_desktop_notify then
      if st.stage == "done" then
        cur_sig = "done:" .. tostring(st.branch or "")
        n_title = tostring(st.work or st.run_id) .. " · 已全部完成"
        n_body = "分支 " .. tostring(st.branch or "-") .. " 已推回原仓库，指挥已完成验收汇报"
      elseif st.waiting_human then
        cur_sig = "wait:" .. tostring(st.waiting_kind) .. ":" .. tostring(st.waiting_reason or ""):sub(1, 48)
        if st.waiting_kind == "acceptance" then
          n_title = tostring(st.work or st.run_id) .. " · 待你验收"
          n_body = "全部子任务已完成并生成汇总报告，请回 Discuss 回复指挥"
        else
          n_title = tostring(st.work or st.run_id) .. " · 需你拍板 (" .. tostring(st.waiting_kind) .. ")"
          n_body = osc777_clean(st.waiting_reason or "指挥正在 Discuss 等你回复")
        end
      end
      if cur_sig and cur_sig ~= last_desktop_sig then
        if tick_num > 1 or st.waiting_human then
          buf[#buf + 1] = string.format("\27]777;notify;%s;%s\7", osc777_clean(n_title), osc777_clean(n_body))
        end
        last_desktop_sig = cur_sig
      elseif not cur_sig then
        last_desktop_sig = nil
      end
    end

    io.write(table.concat(buf))
    io.flush()

    if max_ticks and tick_num >= max_ticks then
      io.write("\27[?25h\n")
      io.flush()
      return { ok = true, ticks = tick_num }
    end

    if rex.sleep then
      rex.sleep(interval)
    else
      rex.exec({ "sleep", tostring(interval) })
    end
  end
end

return M
