-- Non-blocking event-driven orchestrator daemon for oh-my-aiworkflow v2.
-- Runs under `rex do lua/main.lua cmd=daemon run_dir=...`.
--
-- Design invariants:
--   - Disk state.json is the single source of truth; daemon is a crash-safe reconciler.
--   - NEVER call rex.sleep() or long blocking rex.exec() inside rex.on handlers.
--   - Uses OSC 7501 (terminal.program_status_changed) + terminal.child_exited + meta.json.
--   - Deterministic checks run tests & generate diffs; LLMs only code/review/triage/summarize.

local util = require("util")
local config = require("config")
local state = require("state")
local dag = require("dag")
local git = require("git")
local agent = require("agent")
local verify = require("verify")
local rexc = require("rex_compat")
local handoff = require("handoff")
local delivery = require("delivery")

local M = {}

local function now_epoch(ctx)
  if type(ctx) == "table" and type(ctx.now) == "function" then
    return tonumber(ctx.now()) or os.time()
  end
  if type(M._clock) == "function" then
    return tonumber(M._clock()) or os.time()
  end
  return os.time()
end

function M.set_clock(fn)
  local prev = M._clock
  M._clock = fn
  return prev
end

function M.now(ctx)
  return now_epoch(ctx)
end

local function count_active_runs(st)
  local n = 0
  for _ in pairs(st.active_runs or {}) do n = n + 1 end
  return n
end

local function parse_backoff_schedule(cfg)
  local raw = cfg and cfg.settings and cfg.settings.transient_network_backoff_seconds
  if raw == nil then
    return { 15, 30, 45, 60, 120, 240, 480 }
  end
  local out = {}
  if type(raw) == "table" then
    for _, v in ipairs(raw) do
      local n = tonumber(v)
      if n and n >= 0 then out[#out + 1] = n end
    end
    return out
  elseif type(raw) == "string" then
    for tok in raw:gmatch("[^,%s]+") do
      local n = tonumber(tok)
      if n and n >= 0 then out[#out + 1] = n end
    end
    return out
  elseif type(raw) == "number" and raw >= 0 then
    return { raw }
  end
  return { 15, 30, 45, 60, 120, 240, 480 }
end

-- Compute total duration of the union of closed intervals { {s1, e1}, {s2, e2}, ... }.
local function interval_union_seconds(intervals)
  if type(intervals) ~= "table" or #intervals == 0 then return 0 end
  local valid = {}
  for _, iv in ipairs(intervals) do
    local s = tonumber(iv[1])
    local e = tonumber(iv[2])
    if s and e and e > s then
      valid[#valid + 1] = { s, e }
    end
  end
  if #valid == 0 then return 0 end
  table.sort(valid, function(a, b)
    if a[1] == b[1] then return a[2] < b[2] end
    return a[1] < b[1]
  end)
  local total = 0
  local cur_s, cur_e = valid[1][1], valid[1][2]
  for i = 2, #valid do
    local s, e = valid[i][1], valid[i][2]
    if s <= cur_e then
      if e > cur_e then cur_e = e end
    else
      total = total + (cur_e - cur_s)
      cur_s, cur_e = s, e
    end
  end
  total = total + (cur_e - cur_s)
  return total
end

-- Read a finished meta.json if present; returns nil while still running or missing.
local function read_finished_meta(meta_path)
  if not meta_path or not util.file_exists(meta_path) then return nil end
  local meta = util.read_json(meta_path)
  if meta and (meta.status == "done" or meta.status == "error" or meta.status == "timeout" or meta.status == "interrupted") then
    return meta
  end
  return nil
end

-- Subtract a list of excluded intervals { {es, ee}, ... } from [base_s, base_e].
local function subtract_intervals(base_s, base_e, excluded)
  if not base_s or not base_e or base_e <= base_s then return {} end
  if type(excluded) ~= "table" or #excluded == 0 then
    return { { base_s, base_e } }
  end
  local clipped = {}
  for _, ex in ipairs(excluded) do
    local es = tonumber(ex[1])
    local ee = tonumber(ex[2])
    if es and ee and ee > es then
      local cs = math.max(base_s, es)
      local ce = math.min(base_e, ee)
      if ce > cs then
        clipped[#clipped + 1] = { cs, ce }
      end
    end
  end
  if #clipped == 0 then
    return { { base_s, base_e } }
  end
  table.sort(clipped, function(a, b)
    if a[1] == b[1] then return a[2] < b[2] end
    return a[1] < b[1]
  end)
  local out = {}
  local cur = base_s
  for _, iv in ipairs(clipped) do
    if iv[1] > cur then
      out[#out + 1] = { cur, iv[1] }
    end
    if iv[2] > cur then
      cur = iv[2]
    end
  end
  if cur < base_e then
    out[#out + 1] = { cur, base_e }
  end
  return out
end

-- Build active execution intervals for all entries in st.active_runs clipped to [win_start, win_end].
-- Finished runs are truncated at meta.ended_at so delayed ticks or sleep never count idle time.
-- Any OSC `blocked` human-wait intervals recorded on a run are excluded from its active intervals.
local function active_run_intervals(st, win_start, win_end, finished_by_key)
  local intervals = {}
  if not win_start or not win_end or win_end <= win_start then
    return intervals
  end
  for run_key, run_rec in pairs(st.active_runs or {}) do
    local fmeta = nil
    if finished_by_key ~= nil then
      fmeta = finished_by_key[run_key]
    else
      fmeta = read_finished_meta(run_rec.meta_path)
    end
    local r_start = tonumber(run_rec.started_epoch)
      or (fmeta and tonumber(fmeta.started_at))
      or win_start
    local r_end = win_end
    if fmeta then
      local meta_end = tonumber(fmeta.ended_at)
      if meta_end then
        r_end = math.min(win_end, math.max(r_start, meta_end))
      elseif tonumber(fmeta.duration_seconds) then
        r_end = math.min(win_end, r_start + math.max(0, tonumber(fmeta.duration_seconds)))
      end
    end
    local iv_s = math.max(win_start, r_start)
    local iv_e = math.min(win_end, r_end)
    if iv_e > iv_s then
      local excluded = {}
      if type(run_rec.blocked_intervals) == "table" then
        for _, bi in ipairs(run_rec.blocked_intervals) do
          if type(bi) == "table" then
            excluded[#excluded + 1] = bi
          end
        end
      end
      local bs = tonumber(run_rec.blocked_since)
      if bs and r_end > bs then
        excluded[#excluded + 1] = { bs, r_end }
      end
      local pieces = subtract_intervals(iv_s, iv_e, excluded)
      for _, p in ipairs(pieces) do
        intervals[#intervals + 1] = p
      end
    end
  end
  return intervals
end

-- Settle any uncounted active-run time in [ctx._last_busy_epoch, upto_epoch] into st.busy_seconds
-- and advance ctx._last_busy_epoch so pre-dispatch budget checks see up-to-date active runtime.
local function settle_active_busy(ctx, upto_epoch)
  local st = ctx and ctx.st
  if not st then return 0 end
  local now = upto_epoch or now_epoch(ctx)
  if count_active_runs(st) == 0 then
    ctx._last_busy_epoch = nil
    return 0
  end
  local win_start = ctx._last_busy_epoch
  local added = 0
  if win_start and now > win_start then
    local intervals = active_run_intervals(st, win_start, now, nil)
    added = interval_union_seconds(intervals)
    if added > 0 then
      st.busy_seconds = (tonumber(st.busy_seconds) or 0) + added
    end
    ctx._last_busy_epoch = now
  elseif win_start == nil then
    ctx._last_busy_epoch = now
  end
  return added
end

local function has_active_run_for_task(st, tid)
  for _, rec in pairs(st.active_runs or {}) do
    if rec then
      if tid == nil then
        if rec.task_id == nil then return true end
      elseif rec.task_id == tid then
        return true
      end
    end
  end
  return false
end

-- Run a non-test setup command (e.g. lockfile install `setup_cmd`) WITHOUT counting its own duration
-- toward `busy_seconds`, while still settling any parallel active model runs that overlapped with it.
local function run_shell_setup_untimed(ctx, cwd, cmd_str, log_path, timeout_sec)
  settle_active_busy(ctx)
  local res, err = verify.run_shell_check(cwd, cmd_str, log_path, timeout_sec)
  settle_active_busy(ctx)
  return res, err
end

local function run_shell_check_timed(ctx, cwd, cmd_str, log_path, timeout_sec)
  local t0 = now_epoch(ctx)
  local res, err = verify.run_shell_check(cwd, cmd_str, log_path, timeout_sec)
  local t1 = now_epoch(ctx)
  if ctx and ctx.st then
    local win_start = ctx._last_busy_epoch
    local has_active = count_active_runs(ctx.st) > 0
    local intervals = {}
    if has_active and win_start and t1 > win_start then
      intervals = active_run_intervals(ctx.st, win_start, t1, nil)
    end
    if t1 > t0 then
      local test_s = (win_start and win_start > t0) and win_start or t0
      if t1 > test_s then
        intervals[#intervals + 1] = { test_s, t1 }
      end
    end
    local dt = interval_union_seconds(intervals)
    if dt > 0 then
      ctx.st.busy_seconds = (tonumber(ctx.st.busy_seconds) or 0) + dt
    end
    if has_active then
      if win_start then
        if t1 > win_start then ctx._last_busy_epoch = t1 end
      elseif t1 > t0 then
        ctx._last_busy_epoch = t1
      end
    end
  end
  return res, err
end

local function count_visible_runs(st)
  local n = 0
  for _, rec in pairs(st.active_runs or {}) do
    if rec and not rec.detached then n = n + 1 end
  end
  return n
end

local function is_phase_visible(cfg, phase)
  local phases = cfg and cfg.settings and cfg.settings.visible_worker_phases
  if type(phases) ~= "table" then
    return phase == "code"
  end
  return util.contains(phases, phase)
end

-- Close any leftover worker/review/triage/summary/escalate panes of `st.work` from finished rounds
-- or previous tasks before spawning a new task pane (never closes Discuss, Board, or active siblings).
local function close_stale_task_panes(st)
  if not st or not st.session_id or st.session_id == "" or not st.work or st.work == "" then
    return
  end
  local protected = {}
  if st.discuss_block_id then protected[st.discuss_block_id] = true end
  for _, rec in pairs(st.active_runs or {}) do
    if rec and rec.block_id then protected[rec.block_id] = true end
  end
  for _, tid in ipairs(st.task_order or {}) do
    local t = st.tasks and st.tasks[tid]
    if t and t.escalated_block_id and t.escalated_block_id ~= "" then
      protected[t.escalated_block_id] = true
    end
  end
  local prefix = tostring(st.work) .. " : "
  local blocks = rexc.list_blocks(st.session_id) or {}
  for _, b in ipairs(blocks) do
    local bid = b.block_id
    local lbl = tostring(b.label or "")
    local low = lbl:lower()
    if bid
      and not protected[bid]
      and util.starts_with(lbl, prefix)
      and not util.ends_with(low, " : discuss")
      and not util.ends_with(low, ":discuss")
      and not util.ends_with(low, " : discuss:old")
      and not util.ends_with(low, ":discuss:old")
      and not util.ends_with(low, " : board")
      and not util.ends_with(low, ":board")
    then
      pcall(rexc.close_block, st.session_id, bid)
    end
  end
end

local function budget_ok(cfg, st)
  local bonus = type(st.budget_bonus) == "table" and st.budget_bonus or {}
  local base_inv = (cfg.settings and tonumber(cfg.settings.max_total_invocations)) or 0
  if base_inv > 0 then
    local eff_inv = base_inv + (tonumber(bonus.invocations) or 0)
    local used_inv = tonumber(st.total_invocations) or 0
    if used_inv >= eff_inv then
      return false, string.format("total invocation budget exceeded (%d/%d)", used_inv, eff_inv)
    end
  end
  local base_sec = (cfg.settings and tonumber(cfg.settings.max_run_seconds)) or 0
  if base_sec > 0 then
    local eff_sec = base_sec + (tonumber(bonus.seconds) or 0)
    local busy_sec = tonumber(st.busy_seconds) or 0
    if busy_sec >= eff_sec then
      return false, string.format("active runtime budget exceeded (%ds/%ds)", math.floor(busy_sec), math.floor(eff_sec))
    end
  end
  return true
end

local function worktree_dir(st, slot)
  return util.normalize_path(st.clone_dir) .. ".worktrees/" .. tostring(slot)
end

local function is_worktree_occupied_by_other(st, task_id, slot, wt_dir_path)
  local norm_wt = (type(wt_dir_path) == "string" and wt_dir_path ~= "") and util.normalize_path(wt_dir_path) or nil
  for _, tid in ipairs(st.task_order or {}) do
    if tid ~= task_id then
      local ot = st.tasks and st.tasks[tid]
      if ot then
        local holds_pending_wt = (ot.status == "pending")
          and type(ot.worktree_dir) == "string"
          and ot.worktree_dir ~= ""
        if dag.is_active_status(ot.status) or holds_pending_wt then
          if slot ~= nil and ot.worktree_slot == slot then
            return true
          end
          if norm_wt and type(ot.worktree_dir) == "string" and ot.worktree_dir ~= "" and util.normalize_path(ot.worktree_dir) == norm_wt then
            return true
          end
        end
      end
    end
  end
  return false
end

local function can_reuse_task_worktree(st, task_id)
  local t = st.tasks and st.tasks[task_id]
  if not t or type(t.worktree_dir) ~= "string" or t.worktree_dir == "" then
    return false
  end
  if not util.file_exists(util.join_path(t.worktree_dir, ".git")) then
    return false
  end
  if is_worktree_occupied_by_other(st, task_id, t.worktree_slot, t.worktree_dir) then
    return false
  end
  local expected_branch = (type(t.task_branch) == "string" and t.task_branch ~= "")
    and t.task_branch
    or (tostring(st.branch or "") .. "-" .. tostring(task_id))
  if not git.worktree_branch_matches(t.worktree_dir, expected_branch) then
    return false
  end
  return true
end

local function allocate_worktree_slot(st, task_id)
  local t = st.tasks[task_id]
  if t.worktree_slot and t.worktree_dir and can_reuse_task_worktree(st, task_id) then
    return t.worktree_slot
  end
  local used = {}
  for _, tid in ipairs(st.task_order or {}) do
    if tid ~= task_id then
      local ot = st.tasks[tid]
      if ot and ot.worktree_slot then
        local holds_pending_wt = (ot.status == "pending")
          and type(ot.worktree_dir) == "string"
          and ot.worktree_dir ~= ""
        if dag.is_active_status(ot.status) or holds_pending_wt then
          used[ot.worktree_slot] = true
        end
      end
    end
  end
  local slot = 1
  while used[slot] do slot = slot + 1 end
  return slot
end

-- Isolate any stale result-N.md before starting a new coding attempt for round N.
-- Returns one of three explicit outcomes:
--   "none", nil            -> no stale result file existed
--   "archived", dest_path  -> stale file safely moved away and original path verified gone
--   "error", reason        -> archiving/removal failed; original path may still be dirty
local function archive_stale_result(result_path)
  if type(result_path) ~= "string" or result_path == "" or not util.file_exists(result_path) then
    return "none", nil
  end
  local stem = result_path:gsub("%.md$", "")
  local idx = 1
  local archived = string.format("%s.prev-%d.md", stem, idx)
  while util.file_exists(archived) do
    idx = idx + 1
    archived = string.format("%s.prev-%d.md", stem, idx)
  end
  local ok_ren, ren_err = os.rename(result_path, archived)
  if ok_ren then
    if util.file_exists(result_path) then
      return "error", string.format(
        "failed to isolate stale result '%s': file still exists after rename to '%s'",
        result_path, archived
      )
    end
    return "archived", archived
  end

  local content, rerr = util.read_file(result_path)
  if content == nil then
    return "error", string.format(
      "failed to archive stale result '%s': rename failed (%s) and read failed (%s)",
      result_path, tostring(ren_err or "unknown"), tostring(rerr or "unknown")
    )
  end
  local ok_write, werr = util.atomic_write(archived, content)
  if not ok_write then
    return "error", string.format(
      "failed to archive stale result '%s' to '%s': rename failed (%s) and copy failed (%s)",
      result_path, archived, tostring(ren_err or "unknown"), tostring(werr or "unknown")
    )
  end
  local ok_rm, rm_err = os.remove(result_path)
  if not ok_rm or util.file_exists(result_path) then
    return "error", string.format(
      "failed to remove stale result '%s' after copying to '%s': %s",
      result_path, archived, tostring(rm_err or "file still exists")
    )
  end
  return "archived", archived
end

local function write_task_brief(rdir, st, task, round, extra_context)
  local tdir = state.task_dir(rdir, task.id)
  local brief_path = util.join_path(tdir, "task.md")
  local result_path = util.join_path(tdir, string.format("result-%d.md", round))
  local lines = {
    "# Task " .. task.id .. ": " .. (task.title or ""),
    "",
    "- Round: " .. tostring(round),
    "- Spec: " .. tostring(st.spec_path or ""),
    "- Worktree: " .. tostring(task.worktree_dir or ""),
    "- Owns: " .. table.concat(task.owns or {}, ", "),
    "- Accept command: `" .. tostring(task.accept_cmd or "") .. "`",
    "- Write your summary report to: `" .. result_path .. "`",
    "",
    "## Description",
    task.description or "",
    "",
    "## Test Points",
  }
  for _, tp in ipairs(task.test_points or {}) do
    lines[#lines + 1] = "- " .. tp
  end
  if extra_context and extra_context ~= "" then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Rework / Context From Previous Step"
    lines[#lines + 1] = extra_context
  end
  util.atomic_write(brief_path, table.concat(lines, "\n") .. "\n")
  task.brief_contract_version = tonumber(task.contract_version) or 1
  task.brief_spec_path = tostring(st.spec_path or "")
  return brief_path, result_path
end

local function refresh_task_brief(rdir, st, task, round)
  local r = math.max(1, tonumber(round or task.round) or 1)
  local extra = nil
  if task.current_brief_round == r and type(task.current_brief_context) == "string" and task.current_brief_context ~= "" then
    extra = task.current_brief_context
  elseif type(task.pending_rework_context) == "string" and task.pending_rework_context ~= "" then
    extra = task.pending_rework_context
  end
  return write_task_brief(rdir, st, task, r, extra)
end

local function task_deps_done(st, task)
  if not task then return false end
  for _, dep in ipairs(task.depends_on or {}) do
    local dt = st.tasks and st.tasks[dep]
    if not dt or dt.status ~= "done" then
      return false
    end
  end
  return true
end

local function is_queued_resume_task(st, task)
  if not task then return false end
  return task.status == "waiting"
    and not task.waiting_human
    and not (task.escalated_block_id and task.escalated_block_id ~= "")
    and (task.needs_reverify == true or task.budget_blocked_run ~= nil)
    and not has_active_run_for_task(st, task.id)
end

local function is_dep_blocked_resume_task(st, task)
  return is_queued_resume_task(st, task) and not task_deps_done(st, task)
end

local function can_resume_task_now(st, cfg, task)
  if not task or st.freeze_dispatch then return false end
  if not task_deps_done(st, task) then return false end

  local max_par = (cfg.settings and cfg.settings.max_parallel_tasks) or 3
  local lock_pats = (cfg.settings and cfg.settings.lockfile_patterns) or {}
  local task_locks = task.touches_lockfile or dag.task_touches_lockfile(task, lock_pats)

  local occupying = {}
  for _, tid in ipairs(st.task_order or {}) do
    if tid ~= task.id then
      local ot = st.tasks and st.tasks[tid]
      if ot and dag.is_active_status(ot.status) and not is_queued_resume_task(st, ot) then
        occupying[#occupying + 1] = ot
      end
    end
  end

  if #occupying >= max_par then return false end
  for _, ot in ipairs(occupying) do
    if ot.touches_lockfile or dag.task_touches_lockfile(ot, lock_pats) then
      return false
    end
    if task_locks then
      return false
    end
    if dag.owns_overlap(task.owns, ot.owns) then
      return false
    end
  end
  return true
end

local function is_stale_contract(task, expected_cv)
  if not task then return false end
  if task.needs_reverify == true then return true end
  local cur_cv = tonumber(task.contract_version) or 1
  if expected_cv ~= nil and tonumber(expected_cv) ~= cur_cv then
    return true
  end
  if task.verified_contract_version ~= nil and tonumber(task.verified_contract_version) ~= cur_cv then
    return true
  end
  return false
end

-- Settle uncounted active-run time up to now and enforce the runtime/invocation budget.
-- Returns true if dispatch may proceed, or false + reason after recording budget_blocked_run & gate state.
local function enforce_runtime_budget(ctx, opts)
  local cfg, st, rdir = ctx.cfg, ctx.st, ctx.rdir
  settle_active_busy(ctx)
  local ok_b, berr = budget_ok(cfg, st)
  if ok_b then
    return true
  end
  local blocked_opts = {
    task_id = opts.task_id,
    role = opts.role,
    phase = opts.phase or opts.role,
    round = opts.round or 1,
    attempt = tonumber(opts.attempt) or 1,
    cwd = opts.cwd,
    access = opts.access,
    prompt = opts.prompt,
    extra_add_dirs = opts.extra_add_dirs and util.deepcopy(opts.extra_add_dirs) or nil,
    profile_name = opts.profile_name,
    contract_version = opts.contract_version,
  }
  local btask = opts.task_id and st.tasks[opts.task_id] or nil
  if btask then
    btask.status = "waiting"
    btask.budget_blocked_run = blocked_opts
  else
    st.budget_blocked_run = blocked_opts
  end
  state.set_waiting(st, "budget", berr, { "extend_budget", "abort" }, opts.task_id)
  state.save(rdir, st)
  return false, berr
end

local function spawn_wrapped_run(ctx, opts)
  local cfg, st, rdir = ctx.cfg, ctx.st, ctx.rdir
  -- Refresh external control-plane updates (e.g. conductor switch during a long test run)
  -- BEFORE resolving profiles so the new conductor immediately takes over incoming results!
  local disk_st = state.load(rdir)
  if disk_st then
    state.merge_control_updates(disk_st, st)
  end

  local ok_b, berr = enforce_runtime_budget(ctx, opts)
  if not ok_b then
    return nil, berr
  end

  local task = opts.task_id and st.tasks[opts.task_id] or nil
  local prof, perr = agent.resolve_profile(cfg, st, opts.role, task, { profile_name = opts.profile_name })
  if not prof then
    if handoff.is_conductor_subrole(opts.role) and not (cfg.settings and cfg.settings.auto_fallback_conductor_quota == true) then
      local cprof = (st.overrides and st.overrides[opts.role]) or (cfg.roles[opts.role] and cfg.roles[opts.role].profile) or "conductor"
      st.conductor_paused = true
      st.conductor_profile_locked = cprof
      st.freeze_dispatch = true
      st.freeze_reason = tostring(perr)
      if task then
        task.status = "awaiting_conductor"
        task.awaiting_step = opts.phase or opts.role
        task.awaiting_round = opts.round or 1
        task.awaiting_prompt = opts.prompt
      end
      state.set_waiting(st, "conductor_quota", st.freeze_reason, { "resume_conductor", "abort" }, nil)
      handoff.append_live_feed(rdir, "conductor_quota", st.freeze_reason)
      state.save(rdir, st)
      return nil, perr
    end
    if task then
      task.status = "waiting"
      task.waiting_phase = opts.phase or opts.role
      task.waiting_role = opts.role
    end
    state.set_waiting(st, "quota", perr, { "fallback", "retry", "skip", "abort" }, opts.task_id)
    state.save(rdir, st)
    return nil, perr
  end

  local q = agent.preflight_quota(cfg, prof)
  if not q.ok and q.exhausted then
    st.exhausted_profiles[prof.name] = { at = util.now_iso(), reason = q.reason }
    -- Conductor quota rule ALWAYS takes priority over worker auto-fallback!
    if handoff.is_conductor_subrole(opts.role) and not (cfg.settings and cfg.settings.auto_fallback_conductor_quota == true) then
      st.conductor_paused = true
      st.conductor_profile_locked = prof.name
      st.freeze_dispatch = true
      st.freeze_reason = string.format("conductor '%s' quota exhausted (%s); draining active workers & waiting for recovery", prof.name, tostring(q.reason))
      if task then
        task.status = "awaiting_conductor"
        task.awaiting_step = opts.phase or opts.role
        task.awaiting_round = opts.round or 1
        task.awaiting_prompt = opts.prompt
        task.awaiting_contract_version = opts.contract_version or (tonumber(task.contract_version) or 1)
        task.budget_blocked_run = nil
      end
      state.set_waiting(st, "conductor_quota", st.freeze_reason, { "resume_conductor", "abort" }, nil)
      handoff.append_live_feed(rdir, "conductor_quota", st.freeze_reason)
      state.save(rdir, st)
      return nil, q.reason
    end
    if cfg.settings and cfg.settings.auto_fallback_on_quota == true then
      local fb = agent.next_fallback(cfg, st, opts.role, prof.name)
      if fb then
        prof = agent.resolve_profile(cfg, st, opts.role, task, { profile_name = fb })
      end
    end
    if not prof or st.exhausted_profiles[prof.name] then
      if task then
        task.status = "waiting"
        task.waiting_phase = opts.phase or opts.role
        task.waiting_role = opts.role
      end
      state.set_waiting(st, "quota", q.reason, { "fallback", "retry", "skip", "abort" }, opts.task_id)
      state.save(rdir, st)
      return nil, q.reason
    end
  elseif q.warning then
    st.warnings[#st.warnings + 1] = q.warning
  end

  local base_dir = opts.task_id and state.task_dir(rdir, opts.task_id) or rdir
  local attempt_num = tonumber(opts.attempt) or 1
  local attempt_suffix = (attempt_num > 1) and string.format("-a%d", attempt_num) or ""
  local meta_path = util.join_path(base_dir, string.format("meta-%s-r%d%s.json", opts.role, opts.round or 0, attempt_suffix))
  local log_path = util.join_path(base_dir, "logs", string.format("%s-r%d%s.log", opts.role, opts.round or 0, attempt_suffix))
  local out_file = util.join_path(base_dir, string.format("out-%s-r%d%s.txt", opts.role, opts.round or 0, attempt_suffix))

  local role_cfg = cfg.roles[opts.role] or {}
  local add_dirs = { state.project_cache_dir(cfg, st.project), rdir }
  if opts.extra_add_dirs then
    for _, d in ipairs(opts.extra_add_dirs) do add_dirs[#add_dirs + 1] = d end
  end
  local schema_path = role_cfg.schema and util.join_path(cfg._repo_root, role_cfg.schema) or nil
  local timeout_sec = role_cfg.timeout_seconds or (cfg.settings and cfg.settings.default_timeout_seconds) or 3600

  local full_prompt = agent.compose_prompt(cfg, opts.role, opts.prompt or "")
  local child_argv, cerr, initial_sid = agent.build_headless_cmd(cfg, prof, opts.role, {
    cwd = opts.cwd,
    add_dirs = add_dirs,
    prompt = full_prompt,
    schema_path = schema_path,
    output_file = out_file,
    timeout_seconds = timeout_sec,
    access = opts.access,
  })
  if not child_argv then
    if task then
      task.status = "waiting"
      task.waiting_phase = opts.phase or opts.role
      task.waiting_role = opts.role
    end
    state.set_waiting(st, "error", cerr, { "retry", "abort" }, opts.task_id)
    state.save(rdir, st)
    return nil, cerr
  end

  local suffix = opts.task_id and (opts.task_id .. ":" .. opts.role) or opts.role
  local full_label = st.work .. " : " .. suffix
  local wrapped = agent.wrap_command(cfg, {
    role = opts.role,
    task_id = opts.task_id or "",
    title = full_label,
    meta_path = meta_path,
    log_path = log_path,
    cwd = opts.cwd,
    timeout_seconds = timeout_sec,
    interactive = false,
  }, child_argv)

  -- Close any leftover non-active task/summary windows of this workflow run before opening a new one
  local should_sweep = (not cfg.settings or cfg.settings.auto_close_finished_workers ~= false)
  if should_sweep then
    pcall(close_stale_task_panes, st)
  end

  local max_vis = 4
  if cfg.settings and cfg.settings.max_visible_workers ~= nil then
    max_vis = tonumber(cfg.settings.max_visible_workers) or 0
  end
  local phase_name = opts.phase or opts.role
  local show_tab = is_phase_visible(cfg, phase_name) and (count_visible_runs(st) < max_vis)
  local kind = show_tab and "window" or "detached"

  -- Re-settle parallel active time and re-check runtime budget right before spawning a pane,
  -- so slow preflight_quota or pane cleanup cannot slip a new dispatch past the budget ceiling.
  local ok_b2, berr2 = enforce_runtime_budget(ctx, opts)
  if not ok_b2 then
    return nil, berr2
  end

  local run_key = string.format("%s:%s:%d:%d", opts.task_id or "RUN", opts.role, opts.round or 0, now_epoch(ctx))

  -- Reliably archive/remove any stale output file and meta file before launching a new invocation
  -- so Codex/tool parsers can NEVER mistake an older attempt's output for the new attempt's result.
  local function clear_stale_file(fpath, archive_old)
    if type(fpath) ~= "string" or fpath == "" or not util.file_exists(fpath) then
      return true
    end
    if archive_old then
      local stamp = now_epoch(ctx)
      local bak = string.format("%s.stale-%d", fpath, stamp)
      local idx = 1
      while util.file_exists(bak) do
        idx = idx + 1
        bak = string.format("%s.stale-%d-%d", fpath, stamp, idx)
      end
      local ok_ren = os.rename(fpath, bak)
      if not ok_ren then
        os.remove(fpath)
      end
    else
      os.remove(fpath)
    end
    if util.file_exists(fpath) then
      return false, "failed to clear stale artifact before dispatch: " .. tostring(fpath)
    end
    return true
  end

  local ok_cl_out, err_cl_out = clear_stale_file(out_file, true)
  local ok_cl_meta, err_cl_meta = ok_cl_out and clear_stale_file(meta_path, false) or false, err_cl_out
  if not ok_cl_out or not ok_cl_meta then
    local cerr = tostring(err_cl_out or err_cl_meta or "failed to clear stale dispatch artifact")
    if opts.phase == "summary" then
      st.summary_path = nil
      st.stage = "summary"
      local smsg = "汇总派发前清理旧输出文件失败: " .. cerr
      state.set_waiting(st, "summary_failed", smsg, { "retry", "accept", "abort" }, nil)
      handoff.append_live_feed(rdir, "summary_failed", smsg)
      state.save(rdir, st)
    else
      if task then
        task.status = "waiting"
        task.waiting_phase = opts.phase or opts.role
        task.waiting_role = opts.role
      end
      state.set_waiting(st, "error", cerr, { "retry", "abort" }, opts.task_id)
      state.save(rdir, st)
    end
    return nil, cerr
  end

  local pane, serr = rexc.spawn_pane{
    session_id = st.session_id,
    kind = kind,
    label = full_label,
    window_label = full_label,
    focus = false,
    command = wrapped,
    cwd = opts.cwd,
    keep_open = true,
  }
  if not pane then
    if task then
      task.status = "waiting"
      task.waiting_phase = opts.phase or opts.role
      task.waiting_role = opts.role
    end
    state.set_waiting(st, "error", "failed to spawn Rex pane: " .. tostring(serr), { "retry", "abort" }, opts.task_id)
    state.save(rdir, st)
    return nil, serr
  end

  st.total_invocations = (st.total_invocations or 0) + 1
  local run_rec = {
    run_key = run_key,
    task_id = opts.task_id,
    role = opts.role,
    phase = opts.phase or opts.role,
    round = opts.round or 1,
    attempt = tonumber(opts.attempt) or 1,
    net_retry = tonumber(opts.net_retry) or 0,
    profile_name = prof.name,
    tool = prof.tool,
    model = prof.model,
    session_id = initial_sid,
    block_id = pane.block_id,
    window_id = pane.window_id,
    detached = pane.detached,
    meta_path = meta_path,
    log_path = log_path,
    out_file = out_file,
    cwd = opts.cwd,
    access = opts.access,
    prompt = opts.prompt,
    extra_add_dirs = opts.extra_add_dirs,
    contract_version = opts.contract_version or (task and (tonumber(task.contract_version) or 1)) or nil,
    started_at = util.now_iso(),
    started_epoch = now_epoch(ctx),
  }
  st.active_runs[run_key] = run_rec
  if ctx._last_busy_epoch == nil then
    ctx._last_busy_epoch = run_rec.started_epoch
  end
  -- Atomically clear budget_blocked_run and update task/stage in the SAME save that registers active_runs,
  -- so a crash before spawn_pane completes can never lose the blocked phase.
  if opts._resuming_budget_blocked then
    if task then
      task.budget_blocked_run = nil
      if opts.phase == "review" then
        task.status = "reviewing"
      elseif opts.phase == "triage" then
        task.status = "triaging"
      elseif opts.phase == "review_arbiter" then
        task.status = "arbitrating"
      else
        task.status = "working"
      end
    else
      st.budget_blocked_run = nil
      if opts.phase == "summary" then
        st.stage = "summary"
      end
    end
  end
  if task then
    task.last_profile = prof.name
    task.last_tool = prof.tool
    task.last_model = prof.model
    task.last_block_id = pane.block_id
    task.last_log_path = log_path
    if opts.phase == "code" then
      task.coder_profile = prof.name
      task.coder_tool = prof.tool
    end
  end
  state.record_event(st, "dispatch", string.format("dispatched %s (%s/%s)", opts.role, prof.tool, prof.model), {
    task_id = opts.task_id,
    round = opts.round,
    block_id = pane.block_id,
  })
  handoff.append_live_feed(rdir, "dispatch", string.format("%s -> %s (%s/%s, round=%d)", tostring(opts.task_id or "RUN"), opts.role, prof.tool, prof.model, opts.round or 1))
  state.save(rdir, st)
  return run_rec
end

local function dispatch_code(ctx, task_id, extra_context, override_role, dispatch_opts)
  dispatch_opts = dispatch_opts or {}
  local cfg, st, rdir = ctx.cfg, ctx.st, ctx.rdir
  local task = st.tasks[task_id]
  if not dispatch_opts.no_round_increment or (tonumber(task.round) or 0) < 1 then
    task.round = (task.round or 0) + 1
  end
  local round = task.round

  local can_reuse = can_reuse_task_worktree(st, task_id)
  if not can_reuse then
    -- Clear any stale/reused slot or mismatched branch binding before allocating a fresh worktree
    task.worktree_slot = nil
    task.worktree_dir = nil
    task.task_branch = nil
    task.base_sha = nil
  end

  local slot = allocate_worktree_slot(st, task_id)
  local wt_dir = worktree_dir(st, slot)
  local task_branch = st.branch .. "-" .. task_id

  if can_reuse then
    -- Existing assigned worktree (rework / conflict / retry / resume / quota-fallback): KEEP verified dirty worktree and uncommitted work as-is!
    wt_dir = task.worktree_dir
    task_branch = task.task_branch or task_branch
    if type(task.base_sha) ~= "string" or task.base_sha == "" then
      task.base_sha = git.ref_sha(st.clone_dir, "refs/heads/" .. st.branch) or git.head_sha(wt_dir)
    end
  else
    local wt, werr = git.ensure_worktree(st.clone_dir, wt_dir, task_branch, st.branch)
    if not wt then
      task.status = "waiting"
      state.set_waiting(st, "error", "worktree setup failed: " .. tostring(werr), { "retry", "abort" }, task_id)
      state.save(rdir, st)
      return nil, werr
    end
    task.worktree_slot = slot
    task.worktree_dir = wt.worktree_dir
    task.task_branch = wt.branch
    task.base_sha = wt.base_sha
  end
  task.status = "working"
  task.reviewed_tree = nil
  task.verified_contract_version = nil
  task.needs_reverify = nil
  task.tree_mismatch_count = 0
  task.tree_mismatch_round = round

  local pending_ctx = (type(task.pending_rework_context) == "string" and task.pending_rework_context ~= "")
    and task.pending_rework_context
    or nil
  local extra_ctx = (type(extra_context) == "string" and extra_context ~= "")
    and extra_context
    or nil
  local brief_ctx = nil
  if pending_ctx and extra_ctx then
    if pending_ctx == extra_ctx then
      brief_ctx = pending_ctx
    else
      brief_ctx = pending_ctx .. "\n\n" .. extra_ctx
    end
  else
    brief_ctx = pending_ctx or extra_ctx
  end
  task.current_brief_context = brief_ctx
  task.current_brief_round = round
  local brief_path, result_path = write_task_brief(rdir, st, task, round, brief_ctx)
  -- Isolate/archive any stale result-N.md from a prior attempt of the same round
  -- (e.g. manual retry, quota auto-fallback, or working orphan recovery) so a new coding
  -- attempt that produces no result file cannot inherit stale NEEDS_SPEC_CHANGE notices.
  local arch_status, arch_info = archive_stale_result(result_path)
  if arch_status == "error" then
    task.status = "waiting"
    local msg = string.format("%s round %d: %s", task_id, round, tostring(arch_info))
    state.set_waiting(st, "error", msg, { "retry", "abort" }, task_id)
    state.save(rdir, st)
    return nil, msg
  end
  task.worker_spec_change_notice = nil
  task.worker_spec_change_round = nil
  local role = override_role or ((task.complexity == "complex") and "code_complex" or "code_simple")
  task.code_role = role

  local prompt = string.format(
    "Read task brief `%s` and spec `%s`, implement the task in worktree `%s`, run tests for all test points, and write your summary to `%s`. Do NOT git commit or push.",
    brief_path, tostring(st.spec_path or ""), task.worktree_dir, result_path
  )

  -- Preserve task.pending_rework_context until handle_code_done confirms coding completed,
  -- so same-round quota auto-fallback or retry keeps prior-round result/test-log paths in task.md.
  return spawn_wrapped_run(ctx, {
    task_id = task_id,
    role = role,
    phase = "code",
    round = round,
    cwd = task.worktree_dir,
    prompt = prompt,
    contract_version = tonumber(task.contract_version) or 1,
  })
end

local function effective_task_max_rounds(cfg, task)
  local base_max = (cfg and cfg.settings and tonumber(cfg.settings.max_rounds)) or 3
  local ov = task and tonumber(task.max_rounds_override) or 0
  return (ov > base_max) and ov or base_max
end

local function compute_locked_delta_and_drift(wt_dir, prev_tree, cur_tree, fallback_changed, approved_fixes)
  local delta = nil
  if type(wt_dir) == "string" and wt_dir ~= ""
    and type(prev_tree) == "string" and prev_tree ~= ""
    and type(cur_tree) == "string" and cur_tree ~= ""
  then
    if prev_tree == cur_tree then
      delta = {}
    else
      local r = rex.exec({ "git", "diff-tree", "-r", "--name-only", "--no-commit-id", "-z", prev_tree, cur_tree }, { cwd = wt_dir })
      if r and r.ok and type(r.stdout) == "string" then
        delta = {}
        local raw = r.stdout
        local pos = 1
        while pos <= #raw do
          local z = raw:find("\0", pos, true)
          if z then
            local p = raw:sub(pos, z - 1)
            if p ~= "" then delta[#delta + 1] = p end
            pos = z + 1
          else
            local p = raw:sub(pos)
            if p ~= "" then delta[#delta + 1] = p end
            break
          end
        end
      end
    end
  end
  if not delta then
    delta = util.deepcopy(fallback_changed or {})
  end

  local allowed = {}
  for _, af in ipairs(approved_fixes or {}) do
    for _, tf in ipairs((type(af) == "table" and af.target_files) or {}) do
      if type(tf) == "string" and tf ~= "" then
        allowed[#allowed + 1] = tf
      end
    end
  end
  local drift = {}
  if #allowed > 0 then
    for _, f in ipairs(delta) do
      local is_test_file = util.starts_with(f, "tests/") or f:find("/tests/", 1, true) ~= nil or f:find("test_", 1, true) ~= nil
      local ok_target = is_test_file
      if not ok_target then
        for _, pat in ipairs(allowed) do
          if f == pat or (util.ends_with(pat, "/") and util.starts_with(f, pat)) or util.starts_with(f, pat .. "/") then
            ok_target = true
            break
          end
        end
      end
      if not ok_target then
        drift[#drift + 1] = f
      end
    end
  end
  return delta, drift
end

local function handle_task_failure(ctx, task_id, kind, reason, sig)
  local cfg, st, rdir = ctx.cfg, ctx.st, ctx.rdir
  local task = st.tasks[task_id]
  -- max_rounds is the total number of coding rounds per task (e.g. 3 = 1 initial + up to 2 reworks,
  -- extendable once to 4 when `独立总审` authorizes Locked-Checklist convergence).
  local max_rounds = effective_task_max_rounds(cfg, task)

  if sig and sig ~= "" and sig ~= "empty" then
    local thrashed, repeats = verify.record_failure_and_check_thrash(task, sig, cfg)
    if thrashed then
      task.status = "waiting"
      local msg = string.format("%s: repeated failure signature %s (%dx); stopping early", task_id, sig, repeats)
      state.set_waiting(st, "thrashing", msg, { "escalate", "fallback", "retry", "skip", "abort" }, task_id)
      if task.last_block_id then pcall(rexc.reveal_block, st.session_id, task.last_block_id) end
      state.save(rdir, st)
      return
    end
  end

  if (task.round or 0) >= max_rounds then
    task.status = "waiting"
    local msg = string.format("%s reached max rounds (%d): %s", task_id, max_rounds, reason)
    state.set_waiting(st, "max_rounds", msg, { "escalate", "fallback", "retry", "skip", "abort" }, task_id)
    if task.last_block_id then pcall(rexc.reveal_block, st.session_id, task.last_block_id) end
    state.save(rdir, st)
    return
  end

  state.record_event(st, "rework", string.format("%s round %d rework (%s): %s", task_id, task.round or 0, kind, reason), { task_id = task_id })
  state.save(rdir, st)
  dispatch_code(ctx, task_id, reason, task.code_role)
end

local handle_code_done

local function trigger_or_park_reverify(ctx, task_id, event_msg)
  local cfg, st, rdir = ctx.cfg, ctx.st, ctx.rdir
  local task = st.tasks and st.tasks[task_id]
  if not task then return end
  local cur_round = math.max(1, tonumber(task.round) or 1)

  task.reviewed_tree = nil
  task.verified_contract_version = nil
  task.budget_blocked_run = nil
  task.awaiting_step = nil
  task.awaiting_prompt = nil
  task.awaiting_review_path = nil
  task.awaiting_contract_version = nil

  if task.waiting_human or not can_resume_task_now(st, cfg, task) then
    task.status = "waiting"
    task.needs_reverify = true
    state.record_event(
      st,
      "reverify_deferred",
      event_msg or string.format("deferred re-verification for %s (round %d)", task_id, cur_round),
      { task_id = task_id, round = cur_round }
    )
    state.save(rdir, st)
    return
  end

  -- Atomically transition to status="verifying" in the SAME save that clears needs_reverify,
  -- so a crash before handle_code_done's first save is recovered by Step 1c directly into
  -- verification at the same round (never stalled, never rolled back to re-coding).
  task.status = "verifying"
  task.needs_reverify = nil
  refresh_task_brief(rdir, st, task, cur_round)
  state.record_event(
    st,
    "reverify",
    event_msg or string.format("re-verifying %s after mid-run plan update (round %d)", task_id, cur_round),
    { task_id = task_id, round = cur_round }
  )
  state.save(rdir, st)

  handle_code_done(ctx, {
    task_id = task_id,
    round = cur_round,
    role = task.code_role or ((task.complexity == "complex") and "code_complex" or "code_simple"),
    _refresh_brief = true,
  })
end

local function apply_diff_scope_metadata(st, task, task_id, diff_info)
  if not task.base_sha or task.base_sha == "" then
    task.base_sha = diff_info.base_sha
  end
  task.reviewed_tree = diff_info.tree
  if diff_info.drift and not diff_info.drift.ok then
    local msg = string.format("%s modified files outside owns: %s", task_id, table.concat(diff_info.drift.outside, ", "))
    task.scope_drift = diff_info.drift.outside
    st.warnings[#st.warnings + 1] = msg
    state.record_event(st, "scope_drift", msg, { task_id = task_id, files = diff_info.drift.outside })
  else
    task.scope_drift = nil
  end
  if diff_info.drift and #(diff_info.drift.lockfiles or {}) > 0 then
    task.lockfiles_changed = diff_info.drift.lockfiles
    task.touches_lockfile = true
  else
    task.lockfiles_changed = {}
  end
end

local function finish_and_merge_task(ctx, task_id)
  local cfg, st, rdir = ctx.cfg, ctx.st, ctx.rdir
  local task = st.tasks[task_id]
  local tdir = state.task_dir(rdir, task_id)
  local cur_round = math.max(1, tonumber(task.round) or 1)

  local cur_cv = tonumber(task.contract_version) or 1
  local missing_tree_after_change = (not task.reviewed_tree or task.reviewed_tree == "")
    and (cur_cv > 1 or task.verified_contract_version ~= nil)
  if is_stale_contract(task, task.verified_contract_version) or missing_tree_after_change then
    trigger_or_park_reverify(
      ctx,
      task_id,
      string.format("re-verifying %s before merge after mid-run plan update (round %d)", task_id, cur_round)
    )
    return
  end

  -- Compatibility with legacy state.json lacking reviewed_tree: collect once before proceeding.
  if not task.reviewed_tree or task.reviewed_tree == "" then
    local diff_path = util.join_path(tdir, string.format("diff-%d.patch", cur_round))
    local legacy_diff, lderr = verify.collect_diff_and_scope(task.worktree_dir, diff_path, task, cfg)
    if not legacy_diff then
      handle_task_failure(ctx, task_id, "diff_error", tostring(lderr), "diff_error")
      return
    end
    if legacy_diff.has_conflict_markers then
      handle_task_failure(ctx, task_id, "conflict_markers", "Unresolved conflict markers: " .. table.concat(legacy_diff.conflict_marker_hits, ", "), "conflict_markers")
      return
    end
    apply_diff_scope_metadata(st, task, task_id, legacy_diff)
    state.save(rdir, st)
  end

  -- Verify candidate tree right before committing matches the reviewed tree
  local base_ref = (type(task.base_sha) == "string" and task.base_sha ~= "") and task.base_sha or "HEAD"
  local cur_cand, tree_err = git.candidate_tree(task.worktree_dir, base_ref, nil, { tree_only = true })
  if not cur_cand then
    handle_task_failure(ctx, task_id, "diff_error", tostring(tree_err), "diff_error")
    return
  end

  if cur_cand.tree ~= task.reviewed_tree then
    if (tonumber(task.tree_mismatch_round) or 0) ~= cur_round then
      task.tree_mismatch_round = cur_round
      task.tree_mismatch_count = 0
    end
    task.tree_mismatch_count = (tonumber(task.tree_mismatch_count) or 0) + 1
    if task.tree_mismatch_count <= 1 then
      local wmsg = string.format(
        "%s candidate tree changed after review (%s != %s); re-running verify & review (1/1)",
        task_id, tostring(cur_cand.tree):sub(1, 12), tostring(task.reviewed_tree):sub(1, 12)
      )
      st.warnings[#st.warnings + 1] = wmsg
      state.record_event(st, "tree_mismatch", wmsg, {
        task_id = task_id,
        round = cur_round,
        reviewed_tree = task.reviewed_tree,
        actual_tree = cur_cand.tree,
      })
      state.save(rdir, st)
      handle_code_done(ctx, {
        task_id = task_id,
        round = cur_round,
        role = task.code_role or ((task.complexity == "complex") and "code_complex" or "code_simple"),
      })
      return
    else
      task.status = "waiting"
      local wmsg = string.format(
        "%s candidate tree diverged from reviewed tree twice in round %d (reviewed=%s, actual=%s); refusing to commit",
        task_id, cur_round, tostring(task.reviewed_tree):sub(1, 12), tostring(cur_cand.tree):sub(1, 12)
      )
      state.set_waiting(st, "tree_mismatch", wmsg, { "retry", "skip", "abort" }, task_id)
      state.save(rdir, st)
      return
    end
  end

  if not task.base_sha or task.base_sha == "" then
    task.base_sha = cur_cand.base_sha
  end
  task.tree_mismatch_count = 0
  task.status = "merging"
  state.save(rdir, st)

  local commit_res, cerr = git.commit_all(task.worktree_dir, string.format("%s: %s", task_id, task.title or task_id))
  if not commit_res then
    handle_task_failure(ctx, task_id, "commit_failed", tostring(cerr), util.error_signature(tostring(cerr)))
    return
  end

  local prep, perr = git.prepare_merge(st.clone_dir, task.worktree_dir, st.branch, task.task_branch, task.base_sha, task_id)
  if not prep then
    handle_task_failure(ctx, task_id, "merge_error", tostring(perr), util.error_signature(tostring(perr)))
    return
  end

  if prep.status == "empty" then
    task.status = "done"
    task.merged_sha = prep.task_sha
    state.record_event(st, "task_done", task_id .. " completed (no diff)", { task_id = task_id })
    state.save(rdir, st)
    return
  end

  if prep.status == "conflict" then
    task.status = "conflict"
    -- Worktree is now positioned on prep.demand_sha with conflict markers merged in
    task.base_sha = prep.demand_sha
    task.reviewed_tree = nil
    local msg = string.format(
      "Merge conflict in %s (backup ref: %s). Resolve all conflict markers cleanly in worktree and rerun tests.\nFiles: %s",
      task_id, tostring(prep.backup_ref), table.concat(prep.conflicts or {}, ", ")
    )
    handle_task_failure(ctx, task_id, "conflict", msg, "conflict:" .. table.concat(prep.conflicts or {}, ","))
    return
  end

  if prep.status == "needs_retest" or task.needs_merge_test then
    -- Worktree is now rebased cleanly onto prep.demand_sha
    task.base_sha = prep.demand_sha
    -- Mandatory full test on rebased tree BEFORE advancing demand branch
    local pcfg = config.load_project_config(cfg, st.project)
    if task.lockfiles_changed and #(task.lockfiles_changed) > 0 and pcfg and pcfg.setup_cmd then
      run_shell_setup_untimed(ctx, task.worktree_dir, pcfg.setup_cmd, util.join_path(state.task_dir(rdir, task_id), "merge-setup.log"), 600)
    end
    local merge_cmd = (pcfg and pcfg.test_cmd) or task.accept_cmd
    local mlog = util.join_path(state.task_dir(rdir, task_id), string.format("merge-test-%d.log", task.round or 1))
    local tr = run_shell_check_timed(ctx, task.worktree_dir, merge_cmd, mlog, 600)
    if not tr.ok then
      task.needs_merge_test = true
      task.reviewed_tree = nil
      handle_task_failure(ctx, task_id, "merge_test_failed", "Merged test failed on rebased demand branch. See: " .. mlog, tr.signature)
      return
    end
    task.needs_merge_test = false
  end

  local adv, aerr = git.advance_demand_branch(st.clone_dir, st.branch, prep.demand_sha, prep.task_sha)
  if not adv then
    handle_task_failure(ctx, task_id, "advance_failed", tostring(aerr), util.error_signature(tostring(aerr)))
    return
  end

  task.status = "done"
  task.merged_sha = adv.merged_sha
  task.completed_at = util.now_iso()
  state.record_event(st, "task_done", task_id .. " merged -> " .. tostring(adv.merged_sha):sub(1, 8), { task_id = task_id })
  handoff.append_live_feed(rdir, "task_done", string.format("%s merged cleanly -> %s", task_id, tostring(adv.merged_sha):sub(1, 8)))
  state.save(rdir, st)
end

handle_code_done = function(ctx, run_rec)
  local cfg, st, rdir = ctx.cfg, ctx.st, ctx.rdir
  local task_id = run_rec.task_id
  local task = st.tasks[task_id]
  local tdir = state.task_dir(rdir, task_id)
  local round = run_rec.round or task.round or 1
  local start_cv = tonumber(task.contract_version) or 1

  task.status = "verifying"
  task.needs_reverify = nil
  task.budget_blocked_run = nil
  task.reviewed_tree = nil
  task.verified_contract_version = nil
  task.pending_rework_context = nil
  if run_rec._refresh_brief
    or (task.brief_contract_version ~= nil and tonumber(task.brief_contract_version) ~= start_cv)
    or (task.brief_spec_path ~= nil and task.brief_spec_path ~= tostring(st.spec_path or ""))
    or not util.file_exists(util.join_path(tdir, "task.md"))
  then
    refresh_task_brief(rdir, st, task, round)
  end
  state.save(rdir, st)

  local diff_path = util.join_path(tdir, string.format("diff-%d.patch", round))
  -- Pre-accept collection: fast-fail on unresolved conflict markers before running accept_cmd
  local pre_diff, pre_err = verify.collect_diff_and_scope(task.worktree_dir, diff_path, task, cfg)
  if not pre_diff then
    handle_task_failure(ctx, task_id, "diff_error", tostring(pre_err), "diff_error")
    return
  end

  if pre_diff.has_conflict_markers then
    handle_task_failure(ctx, task_id, "conflict_markers", "Unresolved conflict markers: " .. table.concat(pre_diff.conflict_marker_hits, ", "), "conflict_markers")
    return
  end

  local result_path = util.join_path(tdir, string.format("result-%d.md", round))
  local spec_notice, spec_read_err = verify.read_spec_change_notice(result_path)
  if spec_read_err then
    local wmsg = string.format("%s round %d: %s", task_id, round, spec_read_err)
    st.warnings[#st.warnings + 1] = wmsg
    state.record_event(st, "result_read_warning", wmsg, { task_id = task_id, round = round, path = result_path })
  end

  -- Layer 1: Deterministic accept_cmd check (never trust worker self-report!)
  local test_log = util.join_path(tdir, string.format("test-%d.log", round))
  local tr = run_shell_check_timed(ctx, task.worktree_dir, task.accept_cmd, test_log, 600)
  if not tr.ok then
    if spec_notice then
      st.freeze_dispatch = true
      local reason = string.format(
        "%s round %d reported NEEDS_SPEC_CHANGE (accept_cmd failed, exit %d): %s",
        task_id, round, tr.exit_code, spec_notice
      )
      st.freeze_reason = reason
      task.status = "waiting"
      task.spec_change_notice = spec_notice
      task.spec_change_round = round
      task.spec_change_result_path = result_path
      task.spec_change_test_log = test_log
      state.set_waiting(st, "spec_change", reason, { "unfreeze", "abort" }, task_id)
      handoff.append_live_feed(rdir, "spec_change", reason)
      state.save(rdir, st)
      return
    end
    handle_task_failure(
      ctx,
      task_id,
      "test_failed",
      string.format("Accept command `%s` failed (exit %d). See log: `%s`\n%s", task.accept_cmd, tr.exit_code, test_log, util.tail_text(tr.output, 2000)),
      tr.signature
    )
    return
  end

  -- Refresh control-plane state after synchronous accept_cmd check
  local fresh_after_test = state.load(rdir)
  if fresh_after_test then state.merge_control_updates(fresh_after_test, st) end

  if is_stale_contract(task, start_cv) then
    trigger_or_park_reverify(
      ctx,
      task_id,
      string.format("%s contract updated during verification (v%d -> v%d); re-verifying", task_id, start_cv, tonumber(task.contract_version) or 1)
    )
    return
  end

  -- Post-accept authoritative snapshot: includes any unignored files produced by accept_cmd
  local diff_info, derr = verify.collect_diff_and_scope(task.worktree_dir, diff_path, task, cfg)
  if not diff_info then
    handle_task_failure(ctx, task_id, "diff_error", tostring(derr), "diff_error")
    return
  end

  if diff_info.has_conflict_markers then
    handle_task_failure(ctx, task_id, "conflict_markers", "Unresolved conflict markers: " .. table.concat(diff_info.conflict_marker_hits, ", "), "conflict_markers")
    return
  end

  apply_diff_scope_metadata(st, task, task_id, diff_info)
  task.verified_contract_version = start_cv
  if spec_notice then
    task.worker_spec_change_notice = spec_notice
    task.worker_spec_change_round = round
    local wmsg = string.format("%s round %d passed accept_cmd with NEEDS_SPEC_CHANGE note: %s", task_id, round, spec_notice)
    st.warnings[#st.warnings + 1] = wmsg
    state.record_event(st, "worker_spec_change_notice", wmsg, { task_id = task_id, round = round, notice = spec_notice })
  else
    task.worker_spec_change_notice = nil
    task.worker_spec_change_round = nil
  end
  state.save(rdir, st)

  local lc = (type(task.locked_convergence) == "table" and task.locked_convergence.active == true)
    and task.locked_convergence
    or nil
  local use_locked_checklist = (lc ~= nil) and (round >= (tonumber(lc.target_round) or 4))

  local review_prompt = string.format(
    "Review task %s (%s) round %d.\nSpec: `%s`\nTask brief: `%s`\nDiff patch: `%s`\nTest output: `%s`\nWorker result report: `%s`\nTest points: %s\nScope drift outside owns: %s\nOutput strict JSON matching review schema.",
    task_id,
    task.title or "",
    round,
    tostring(st.spec_path or ""),
    util.join_path(tdir, "task.md"),
    diff_path,
    test_log,
    result_path,
    rex.json.encode(task.test_points or {}),
    rex.json.encode(task.scope_drift or {})
  )

  -- Feed prior rejected findings on Round >= 2 so zero-memory reviewers do NOT repeat already-rejected non-defects!
  if not use_locked_checklist and type(task.rejected_findings) == "table" and #task.rejected_findings > 0 then
    local rej_lines = {}
    local start_idx = math.max(1, #task.rejected_findings - 12)
    for i = start_idx, #task.rejected_findings do
      local rf = task.rejected_findings[i]
      if type(rf) == "table" then
        rej_lines[#rej_lines + 1] = string.format("- [r%s %s] %s", tostring(rf.round or "?"), tostring(rf.finding_id or "-"), util.trim(tostring(rf.reason or "")):sub(1, 220))
      end
    end
    if #rej_lines > 0 then
      review_prompt = review_prompt .. "\n\nPrior Rejected Findings (already adjudicated out-of-scope or compliant with frozen Spec; do NOT re-raise if code facts did not regress):\n" .. table.concat(rej_lines, "\n")
    end
  end

  -- Apply `总审锁定核销模式 (Locked-Checklist Mode)` following `@poteto` Harness Engineering guardrails!
  local review_profile_override = nil
  if use_locked_checklist then
    local delta_files, locked_drift = compute_locked_delta_and_drift(
      task.worktree_dir,
      lc.pre_rework_tree,
      diff_info.tree,
      diff_info.changed_files,
      lc.approved_fixes
    )
    task.locked_delta_files = delta_files
    task.locked_target_drift = locked_drift
    state.save(rdir, st)

    local fix_checklist = {}
    for _, af in ipairs(lc.approved_fixes or {}) do
      fix_checklist[#fix_checklist + 1] = string.format(
        "- [%s] Target files: %s\n  Fix requirement: %s\n  Required external behavior assertion (@poteto contract): %s",
        tostring(af.finding_id or "-"),
        rex.json.encode(af.target_files or {}),
        tostring(af.fix_instruction or ""),
        tostring(af.behavior_assertion or "")
      )
    end
    local sealed_lines = {}
    for _, sr in ipairs(lc.sealed_rejects or {}) do
      sealed_lines[#sealed_lines + 1] = string.format(
        "- [%s] %s (Sealed reason: %s)",
        tostring(sr.finding_id or "-"),
        tostring(sr.issue or ""),
        tostring(sr.reason or "")
      )
    end
    review_prompt = review_prompt .. "\n\n" .. table.concat({
      "[LOCKED-CHECKLIST MODE · 总审锁定核销契约 (@poteto Harness Guardrails)]",
      "Arbiter report: `" .. tostring(lc.arbiter_md_path or "") .. "`",
      "Narrow delta files modified since Round " .. tostring(lc.source_round or 3) .. ": " .. rex.json.encode(delta_files),
      "Files modified outside Arbiter target_files (excluding tests/): " .. rex.json.encode(locked_drift),
      "1. ONLY verify the Approved Fixes checklist below + direct regressions in the narrow delta files above.",
      "2. STRICTLY enforce @poteto Deslop Iron Rules on the Round " .. tostring(round) .. " patch: flag `major`/`blocker` if the worker mocked out the subject under test, swallowed real exceptions (`except: pass`/empty `catch`/blanket `pcall`), hardcoded test-sample band-aids instead of fixing root causes, left narrative changelog comments/dead code, omitted Red-Then-Green bug reproduction assertions, or omitted `Prove It Works` physical output in `" .. result_path .. "`.",
      "3. DO NOT re-open or raise `blocker`/`major` findings on untouched code or any item in the Sealed Scope-Creep Blacklist below.",
      "",
      "Approved Fixes Checklist (verify 100%):",
      (#fix_checklist > 0 and table.concat(fix_checklist, "\n") or "- (none)"),
      "",
      "Sealed Scope-Creep Blacklist (strictly out-of-scope / forbidden to re-litigate):",
      (#sealed_lines > 0 and table.concat(sealed_lines, "\n") or "- (none)"),
    }, "\n")

    if lc.review_mode == "arbiter_takeover" then
      local arb_prof = agent.resolve_profile(cfg, st, "review_arbiter", task)
      if arb_prof and arb_prof.name then
        review_profile_override = arb_prof.name
      end
    end
  end

  if spec_notice then
    review_prompt = review_prompt .. string.format(
      "\nWorker NEEDS_SPEC_CHANGE note (from `%s`):\n%s\nEvaluate whether a real spec or scope change is required.",
      result_path,
      spec_notice
    )
  elseif spec_read_err then
    review_prompt = review_prompt .. string.format(
      "\nWarning: worker result report could not be read (%s); verify completeness and any spec/scope issues directly from the diff and test log.",
      spec_read_err
    )
  end

  -- If conductor is paused on quota AND reviewer uses the same exhausted profile, park cleanly!
  local rev_prof = agent.resolve_profile(cfg, st, "review", task, { profile_name = review_profile_override })
  if st.conductor_paused and (not rev_prof or rev_prof.name == st.conductor_profile_locked) then
    task.status = "awaiting_conductor"
    task.awaiting_step = "review"
    task.awaiting_round = round
    task.awaiting_prompt = review_prompt
    task.awaiting_contract_version = start_cv
    st.pending_conductor_reports = st.pending_conductor_reports or {}
    st.pending_conductor_reports[#st.pending_conductor_reports + 1] = {
      task_id = task_id,
      round = round,
      outcome = "awaiting_review",
      diff_path = diff_path,
      test_log = test_log,
    }
    handoff.append_live_feed(rdir, "parked_for_conductor", string.format("%s passed accept_cmd; parked awaiting conductor recovery for review", task_id))
    state.save(rdir, st)
    return
  end

  -- Layer 2: Independent read-only review (brand-new session, zero coder context)
  task.status = "reviewing"
  state.save(rdir, st)

  spawn_wrapped_run(ctx, {
    task_id = task_id,
    role = "review",
    phase = "review",
    round = round,
    cwd = task.worktree_dir,
    access = "read-only",
    prompt = review_prompt,
    profile_name = review_profile_override,
    contract_version = start_cv,
  })
end

local function build_triage_prompt(rdir, st, task, task_id, round)
  local tdir = state.task_dir(rdir, task_id)
  local diff_path = util.join_path(tdir, string.format("diff-%d.patch", round))
  local test_log = util.join_path(tdir, string.format("test-%d.log", round))
  local review_path = util.join_path(tdir, string.format("review-%d.json", round))
  local triage_prompt = string.format(
    "Triage review findings for task %s round %d.\nSpec: `%s`\nTask brief: `%s`\nDiff patch: `%s`\nTest output: `%s`\nReview JSON: `%s`\nOutput strict JSON matching triage schema.",
    task_id,
    round,
    tostring(st.spec_path or ""),
    util.join_path(tdir, "task.md"),
    diff_path,
    test_log,
    review_path
  )
  local result_path = util.join_path(tdir, string.format("result-%d.md", round))
  local worker_notice = nil
  if task and task.worker_spec_change_notice and (task.worker_spec_change_round == nil or task.worker_spec_change_round == round) then
    worker_notice = task.worker_spec_change_notice
  else
    worker_notice = verify.read_spec_change_notice(result_path)
  end
  if worker_notice then
    triage_prompt = triage_prompt .. string.format(
      "\nWorker NEEDS_SPEC_CHANGE note (from `%s`):\n%s\nConsider this note when triaging findings and deciding whether needs_spec_change is warranted.",
      result_path,
      worker_notice
    )
  end
  if task and type(task.locked_convergence) == "table" and task.locked_convergence.active == true and round >= (tonumber(task.locked_convergence.target_round) or 4) then
    triage_prompt = triage_prompt .. string.format(
      "\n[LOCKED-CHECKLIST ROUND %d CONVERGENCE]: Arbiter report at `%s` sealed prior scope-creep items. Reject any finding that re-litigates sealed out-of-scope items or proposes secondary defensive enhancements outside `01-spec.md`; only mark `fix` for unfixed Approved Fixes, @poteto Deslop violations (fake mocked tests, swallowed errors, hardcoded test hacks), or genuine regressions.",
      round,
      tostring(task.locked_convergence.arbiter_md_path or "")
    )
  end
  return triage_prompt, review_path, diff_path, test_log
end

local function build_review_arbiter_prompt(rdir, st, task, task_id, round)
  local tdir = state.task_dir(rdir, task_id)
  local diff_path = util.join_path(tdir, string.format("diff-%d.patch", round))
  local test_log = util.join_path(tdir, string.format("test-%d.log", round))
  local review_path = util.join_path(tdir, string.format("review-%d.json", round))
  local result_path = util.join_path(tdir, string.format("result-%d.md", round))

  local prior_history = {}
  for r = 1, round - 1 do
    local pr_rev = util.join_path(tdir, string.format("review-%d.json", r))
    local pr_tri = util.join_path(tdir, string.format("triage-%d.json", r))
    if util.file_exists(pr_rev) or util.file_exists(pr_tri) then
      prior_history[#prior_history + 1] = string.format("round %d: review=`%s`, triage=`%s`", r, pr_rev, pr_tri)
    end
  end

  local lines = {
    string.format(
      "Conduct zero-memory Anti-Scope-Creep Arbitration (独立总审 · 任务二) for task %s (%s) after %d consecutive reviews failed to converge.",
      task_id,
      tostring(task and task.title or ""),
      round
    ),
    string.format("Frozen Spec (check Out of Scope / 非目标 strictly): `%s`", tostring(st.spec_path or "")),
    string.format("Task brief (`owns` & `test_points`): `%s`", util.join_path(tdir, "task.md")),
    string.format("Current candidate diff patch: `%s`", diff_path),
    string.format("Current deterministic test log (PASSED): `%s`", test_log),
    string.format("Worker result report: `%s`", result_path),
    string.format("Latest Review JSON to audit (cover EVERY finding_id 1:1): `%s`", review_path),
    string.format("Prior rejected findings on this task: %s", rex.json.encode((task and task.rejected_findings) or {})),
  }
  if #prior_history > 0 then
    lines[#lines + 1] = "Prior review/triage artifacts:\n- " .. table.concat(prior_history, "\n- ")
  end
  local worker_notice = nil
  if task and task.worker_spec_change_notice and (task.worker_spec_change_round == nil or task.worker_spec_change_round == round) then
    worker_notice = task.worker_spec_change_notice
  else
    worker_notice = verify.read_spec_change_notice(result_path)
  end
  if worker_notice then
    lines[#lines + 1] = string.format("Worker NEEDS_SPEC_CHANGE note (from `%s`):\n%s", result_path, worker_notice)
  end
  lines[#lines + 1] = "Audit whether the reviewer's findings are genuine spec/bug/Deslop defects (`must_fix`) or out-of-scope divergence (`scope_creep_reject`), choose the Round " .. tostring(round + 1) .. " review mode (`locked_checklist` vs `arbiter_takeover`), and output strict JSON matching review_arbiter schema."
  return table.concat(lines, "\n"), review_path, diff_path, test_log
end

local function handle_review_done(ctx, run_rec, parsed_out)
  local cfg, st, rdir = ctx.cfg, ctx.st, ctx.rdir
  local task_id = run_rec.task_id
  local task = st.tasks[task_id]
  local tdir = state.task_dir(rdir, task_id)
  local round = run_rec.round or task.round or 1

  if is_stale_contract(task, run_rec.contract_version) then
    trigger_or_park_reverify(
      ctx,
      task_id,
      string.format("%s review result from stale contract v%s discarded (current v%d)", task_id, tostring(run_rec.contract_version or "?"), tonumber(task and task.contract_version) or 1)
    )
    return
  end

  local review_input = parsed_out.structured
  if review_input == nil then
    review_input = parsed_out.text or ""
  end
  local review_data, rerr = verify.parse_review(review_input)
  if not review_data then
    if (tonumber(run_rec.attempt) or 1) < 2 and run_rec.prompt then
      state.record_event(st, "transient_retry", string.format("%s review returned invalid JSON (%s); auto-retrying attempt 2/2", tostring(task_id), tostring(rerr)))
      state.save(rdir, st)
      spawn_wrapped_run(ctx, {
        task_id = task_id,
        role = run_rec.role,
        phase = "review",
        round = round,
        attempt = (tonumber(run_rec.attempt) or 1) + 1,
        cwd = run_rec.cwd,
        access = "read-only",
        prompt = run_rec.prompt,
        contract_version = run_rec.contract_version or (tonumber(task and task.contract_version) or 1),
      })
      return
    end
    if task then
      task.status = "waiting"
      task.waiting_phase = "review"
      task.waiting_role = run_rec.role or "review"
    end
    state.set_waiting(st, "error", task_id .. " review returned invalid JSON: " .. tostring(rerr), { "retry", "skip", "abort" }, task_id)
    state.save(rdir, st)
    return
  end

  local review_path = util.join_path(tdir, string.format("review-%d.json", round))
  util.write_json(review_path, review_data, true, verify.REVIEW_JSON_SHAPE)
  handoff.append_live_feed(rdir, "review_done", string.format("%s round %d review verdict=%s findings=%d (%s)", task_id, round, tostring(review_data.verdict), #(review_data.findings or {}), review_path))

  local diff_path = util.join_path(tdir, string.format("diff-%d.patch", round))
  local test_log = util.join_path(tdir, string.format("test-%d.log", round))

  if review_data.verdict == "pass" and review_data.test_coverage_ok == true and #(review_data.findings or {}) == 0 then
    if st.conductor_paused then
      st.pending_conductor_reports = st.pending_conductor_reports or {}
      st.pending_conductor_reports[#st.pending_conductor_reports + 1] = {
        task_id = task_id,
        round = round,
        outcome = "passed_and_merging",
        findings = 0,
        review_path = review_path,
        test_log = test_log,
        diff_path = diff_path,
      }
    end
    finish_and_merge_task(ctx, task_id)
    return
  end

  local base_max_rounds = (cfg.settings and tonumber(cfg.settings.max_rounds)) or 3
  local should_invoke_arbiter = (cfg.roles and cfg.roles.review_arbiter ~= nil)
    and (cfg.settings == nil or cfg.settings.enable_review_arbiter ~= false)
    and (round >= base_max_rounds)
    and (task ~= nil and not task.arbiter_intervened)

  if should_invoke_arbiter then
    local arbiter_prompt = build_review_arbiter_prompt(rdir, st, task, task_id, round)
    task.status = "arbitrating"
    state.record_event(
      st,
      "arbiter_triggered",
      string.format("%s reached %d review rounds without converging (%d findings); delegating to 独立总审 (review_arbiter)", task_id, round, #(review_data.findings or {})),
      { task_id = task_id, round = round, findings = #(review_data.findings or {}) }
    )
    handoff.append_live_feed(
      rdir,
      "arbiter_triggered",
      string.format("%s round %d still has %d findings -> delegating anti-scope-creep audit to 独立总审 (review_arbiter)", task_id, round, #(review_data.findings or {}))
    )
    state.save(rdir, st)

    spawn_wrapped_run(ctx, {
      task_id = task_id,
      role = "review_arbiter",
      phase = "review_arbiter",
      round = round,
      cwd = task.worktree_dir,
      access = "read-only",
      prompt = arbiter_prompt,
      contract_version = run_rec.contract_version or (tonumber(task and task.contract_version) or 1),
    })
    return
  end

  local triage_prompt = build_triage_prompt(rdir, st, task, task_id, round)

  -- If conductor is paused waiting for quota recovery, park cleanly with full report queued!
  if st.conductor_paused then
    task.status = "awaiting_conductor"
    task.awaiting_step = "triage"
    task.awaiting_round = round
    task.awaiting_review_path = review_path
    task.awaiting_prompt = triage_prompt
    task.awaiting_contract_version = run_rec.contract_version or (tonumber(task and task.contract_version) or 1)
    st.pending_conductor_reports = st.pending_conductor_reports or {}
    st.pending_conductor_reports[#st.pending_conductor_reports + 1] = {
      task_id = task_id,
      round = round,
      outcome = "awaiting_triage",
      findings = #(review_data.findings or {}),
      review_path = review_path,
      test_log = test_log,
      diff_path = diff_path,
    }
    handoff.append_live_feed(rdir, "parked_for_conductor", string.format("%s finished test+review (%d findings); parked awaiting conductor recovery for triage", task_id, #(review_data.findings or {})))
    state.save(rdir, st)
    return
  end

  -- Layer 3: Independent triage over all findings
  task.status = "triaging"
  state.save(rdir, st)

  spawn_wrapped_run(ctx, {
    task_id = task_id,
    role = "triage",
    phase = "triage",
    round = round,
    cwd = task.worktree_dir,
    access = "read-only",
    prompt = triage_prompt,
    contract_version = run_rec.contract_version or (tonumber(task and task.contract_version) or 1),
  })
end

local function handle_triage_done(ctx, run_rec, parsed_out)
  local cfg, st, rdir = ctx.cfg, ctx.st, ctx.rdir
  local task_id = run_rec.task_id
  local task = st.tasks[task_id]
  local tdir = state.task_dir(rdir, task_id)
  local round = run_rec.round or task.round or 1

  if is_stale_contract(task, run_rec.contract_version) then
    trigger_or_park_reverify(
      ctx,
      task_id,
      string.format("%s triage result from stale contract v%s discarded (current v%d)", task_id, tostring(run_rec.contract_version or "?"), tonumber(task and task.contract_version) or 1)
    )
    return
  end

  local review_path = util.join_path(tdir, string.format("review-%d.json", round))
  local review_data, rev_read_err = util.read_json(review_path)
  if type(review_data) ~= "table" then
    local terr = "failed to read review file " .. review_path .. ": " .. tostring(rev_read_err or "invalid JSON")
    if task then
      task.status = "waiting"
      task.waiting_phase = "review"
      task.waiting_role = "review"
    end
    state.set_waiting(st, "error", task_id .. " triage cannot proceed: " .. terr, { "retry", "skip", "abort" }, task_id)
    state.save(rdir, st)
    return
  end

  local triage_input = parsed_out.structured
  if triage_input == nil then
    triage_input = parsed_out.text or ""
  end
  local triage_data, terr = verify.parse_triage(triage_input, review_data)
  if not triage_data then
    if (tonumber(run_rec.attempt) or 1) < 2 and run_rec.prompt then
      state.record_event(st, "transient_retry", string.format("%s triage returned invalid JSON (%s); auto-retrying attempt 2/2", tostring(task_id), tostring(terr)))
      state.save(rdir, st)
      spawn_wrapped_run(ctx, {
        task_id = task_id,
        role = run_rec.role,
        phase = "triage",
        round = round,
        attempt = (tonumber(run_rec.attempt) or 1) + 1,
        cwd = run_rec.cwd,
        access = "read-only",
        prompt = run_rec.prompt,
        contract_version = run_rec.contract_version or (tonumber(task and task.contract_version) or 1),
      })
      return
    end
    if task then
      task.status = "waiting"
      task.waiting_phase = "triage"
      task.waiting_role = run_rec.role or "triage"
    end
    state.set_waiting(st, "error", task_id .. " triage returned invalid JSON: " .. tostring(terr), { "retry", "skip", "abort" }, task_id)
    state.save(rdir, st)
    return
  end

  local triage_path = util.join_path(tdir, string.format("triage-%d.json", round))
  util.write_json(triage_path, triage_data, true, verify.TRIAGE_JSON_SHAPE)
  handoff.append_live_feed(rdir, "triage_done", string.format("%s round %d triage decision=%s (%s)", task_id, round, tostring(triage_data.decision), triage_path))

  -- Persist rejected findings so summary includes them for human inspection
  task.rejected_findings = task.rejected_findings or {}
  local fix_lines = {}
  for _, item in ipairs(triage_data.items or {}) do
    if item.action == "reject" then
      task.rejected_findings[#task.rejected_findings + 1] = {
        round = round,
        finding_id = item.finding_id,
        reason = item.reason,
      }
    elseif item.action == "fix" then
      fix_lines[#fix_lines + 1] = string.format("- [%s] %s", tostring(item.finding_id), tostring(item.reason))
    end
  end

  if triage_data.decision == "needs_spec_change" then
    st.freeze_dispatch = true
    st.freeze_reason = triage_data.spec_change_reason or (task_id .. " needs spec change")
    task.status = "waiting"
    state.set_waiting(st, "spec_change", st.freeze_reason, { "unfreeze", "abort" }, task_id)
    state.save(rdir, st)
    return
  end

  if triage_data.decision == "rework" then
    local reason = "Review findings marked fix:\n" .. table.concat(fix_lines, "\n") .. "\nFull triage: `" .. triage_path .. "`"
    local sig = util.error_signature(table.concat(fix_lines, "\n"))
    handle_task_failure(ctx, task_id, "review_rework", reason, sig)
    return
  end

  finish_and_merge_task(ctx, task_id)
end

local function handle_review_arbiter_done(ctx, run_rec, parsed_out)
  local cfg, st, rdir = ctx.cfg, ctx.st, ctx.rdir
  local task_id = run_rec.task_id
  local task = st.tasks[task_id]
  local tdir = state.task_dir(rdir, task_id)
  local round = run_rec.round or (task and task.round) or 3

  if is_stale_contract(task, run_rec.contract_version) then
    trigger_or_park_reverify(
      ctx,
      task_id,
      string.format("%s review_arbiter result from stale contract v%s discarded (current v%d)", task_id, tostring(run_rec.contract_version or "?"), tonumber(task and task.contract_version) or 1)
    )
    return
  end

  local review_path = util.join_path(tdir, string.format("review-%d.json", round))
  local review_data, rev_read_err = util.read_json(review_path)
  if type(review_data) ~= "table" then
    local terr = "failed to read review file " .. review_path .. ": " .. tostring(rev_read_err or "invalid JSON")
    if task then
      task.status = "waiting"
      task.waiting_phase = "review"
      task.waiting_role = "review"
    end
    state.set_waiting(st, "error", task_id .. " review_arbiter cannot proceed: " .. terr, { "retry", "skip", "abort" }, task_id)
    state.save(rdir, st)
    return
  end

  local arb_input = parsed_out.structured
  if arb_input == nil then
    arb_input = parsed_out.text or ""
  end
  local arb_data, aerr = verify.parse_review_arbiter(arb_input, review_data)
  if not arb_data then
    if (tonumber(run_rec.attempt) or 1) < 2 and run_rec.prompt then
      state.record_event(st, "transient_retry", string.format("%s review_arbiter returned invalid JSON (%s); auto-retrying attempt 2/2", tostring(task_id), tostring(aerr)))
      state.save(rdir, st)
      spawn_wrapped_run(ctx, {
        task_id = task_id,
        role = run_rec.role or "review_arbiter",
        phase = "review_arbiter",
        round = round,
        attempt = (tonumber(run_rec.attempt) or 1) + 1,
        cwd = run_rec.cwd,
        access = "read-only",
        prompt = run_rec.prompt,
        contract_version = run_rec.contract_version or (tonumber(task and task.contract_version) or 1),
      })
      return
    end
    if task then
      task.status = "waiting"
      task.waiting_phase = "review_arbiter"
      task.waiting_role = run_rec.role or "review_arbiter"
    end
    state.set_waiting(st, "error", task_id .. " review_arbiter returned invalid JSON: " .. tostring(aerr), { "retry", "fallback", "skip", "abort" }, task_id)
    state.save(rdir, st)
    return
  end

  local arb_json_path = util.join_path(tdir, string.format("arbiter-%d.json", round))
  local arb_md_path = util.join_path(tdir, string.format("arbiter-%d.md", round))
  util.write_json(arb_json_path, arb_data, true, verify.REVIEW_ARBITER_JSON_SHAPE)
  local prof_obj = cfg.profiles and cfg.profiles[run_rec.profile_name] and util.deepcopy(cfg.profiles[run_rec.profile_name]) or nil
  if prof_obj then prof_obj.name = run_rec.profile_name end
  local arb_md = verify.format_review_arbiter_markdown(arb_data, review_data, st, task, round, prof_obj)
  util.atomic_write(arb_md_path, arb_md)

  local fmap = {}
  for _, f in ipairs(review_data.findings or {}) do
    if type(f) == "table" and f.id then fmap[util.trim(f.id)] = f end
  end

  task.arbiter_intervened = true
  task.arbiter_round = round
  task.arbiter_decision = arb_data.decision
  task.arbiter_review_mode = arb_data.review_mode
  task.arbiter_report_path = arb_md_path
  task.arbiter_json_path = arb_json_path
  if arb_data.ratchet_suggestion and util.trim(arb_data.ratchet_suggestion) ~= "" then
    task.arbiter_ratchet_suggestion = util.trim(arb_data.ratchet_suggestion)
  end

  task.rejected_findings = task.rejected_findings or {}
  local approved_fixes = {}
  local sealed_rejects = {}
  local fix_brief_lines = {}

  for _, item in ipairs(arb_data.items or {}) do
    local orig = fmap[item.finding_id] or {}
    if item.classification == "scope_creep_reject" then
      task.rejected_findings[#task.rejected_findings + 1] = {
        round = round,
        finding_id = item.finding_id,
        by = "arbiter",
        reason = "[独立总审封存扩散] " .. tostring(item.reason),
      }
      sealed_rejects[#sealed_rejects + 1] = {
        finding_id = item.finding_id,
        severity = orig.severity,
        location = orig.location,
        issue = orig.issue,
        reason = item.reason,
      }
    elseif item.classification == "must_fix" then
      approved_fixes[#approved_fixes + 1] = {
        finding_id = item.finding_id,
        severity = orig.severity,
        location = orig.location,
        fix_instruction = item.fix_instruction,
        behavior_assertion = item.behavior_assertion,
        target_files = util.deepcopy(item.target_files or {}),
        reason = item.reason,
      }
      fix_brief_lines[#fix_brief_lines + 1] = string.format(
        "- **[%s]**（允许修改范围: `%s`）\n  - 根因修复要求: %s\n  - 外部行为契约断言 (`@poteto` 必测): %s",
        tostring(item.finding_id),
        (#(item.target_files or {}) > 0) and table.concat(item.target_files, ", ") or tostring(orig.location or "-"),
        tostring(item.fix_instruction),
        tostring(item.behavior_assertion)
      )
    end
  end

  handoff.append_live_feed(
    rdir,
    "arbiter_done",
    string.format(
      "%s round %d arbiter decision=%s (must_fix=%d, sealed_scope_creep=%d, mode=%s, report=%s)",
      task_id, round, tostring(arb_data.decision), #approved_fixes, #sealed_rejects, tostring(arb_data.review_mode), arb_md_path
    )
  )
  state.record_event(
    st,
    "arbiter_done",
    string.format("%s arbiter decision=%s (must_fix=%d, sealed=%d, review_mode=%s)", task_id, tostring(arb_data.decision), #approved_fixes, #sealed_rejects, tostring(arb_data.review_mode)),
    { task_id = task_id, round = round, decision = arb_data.decision, review_mode = arb_data.review_mode }
  )

  if arb_data.decision == "needs_spec_change" then
    st.freeze_dispatch = true
    st.freeze_reason = arb_data.spec_change_reason or (task_id .. " needs spec change (flagged by arbiter)")
    task.status = "waiting"
    state.set_waiting(st, "spec_change", st.freeze_reason, { "unfreeze", "abort" }, task_id)
    state.save(rdir, st)
    return
  end

  if arb_data.decision == "pass" then
    -- 100% of reviewer findings were scope creep / out-of-scope! Merge immediately without wasting Round 4!
    state.save(rdir, st)
    finish_and_merge_task(ctx, task_id)
    return
  end

  -- `converge_rework`: authorize exactly ONE Locked-Checklist convergence round (`round + 1`, e.g. Round 4)
  local target_round = round + 1
  task.max_rounds_override = math.max(tonumber(task.max_rounds_override) or 0, target_round)
  task.locked_convergence = {
    active = true,
    source_round = round,
    target_round = target_round,
    pre_rework_tree = task.reviewed_tree,
    review_mode = arb_data.review_mode,
    review_mode_reason = arb_data.review_mode_reason,
    summary = arb_data.summary,
    ratchet_suggestion = arb_data.ratchet_suggestion,
    arbiter_md_path = arb_md_path,
    arbiter_json_path = arb_json_path,
    approved_fixes = approved_fixes,
    sealed_rejects = sealed_rejects,
  }
  -- Clear prior thrashing signatures when entering the Arbiter-locked surgical round so a reshaped checklist runs cleanly
  task.error_signatures = {}

  local locked_rework_brief = table.concat({
    string.format("### 🔒 总审锁定核销模式（Locked-Checklist Mode · 第 %d 轮唯一收敛返工，严格遵循 `@poteto` 工程护栏）", target_round),
    string.format("独立总审已封存 %d 条范围扩散意见（已无需处理），仅核准以下 **%d 条必修项**（完整仲裁报告：`%s`）：", #sealed_rejects, #approved_fixes, arb_md_path),
    table.concat(fix_brief_lines, "\n"),
    "",
    "**本轮硬性工程纪律（违反任一条将在闭环复审中直接判 `major`/`blocker`）**：",
    "1. **窄变更外科手术**：仅修改上述核准项指定的 `target_files` 与对应测试文件，**严禁**触碰已封存的扩散项或顺带重构无关代码扩大 diff。",
    "2. **测外部真实行为 & 先红后绿**：按每条的「外部行为契约断言」补齐真实输入→输出测试（缺陷修复须先红后绿复现），**严禁**把被测核心逻辑 Mock 掉做自嗨假单测。",
    "3. **修根因 & 零脏代码（Deslop）**：**严禁**用 `except: pass` / 空 `catch` / 无差别 `pcall` 静默吞真错，**严禁**针对测试样本硬编码特判，**严禁**写 PR 流水账注释或留僵尸代码。",
    string.format("4. **物理行为实证（Prove It Works）**：在 `result-%d.md` 中必须附上关键行为验证的真实运行输出摘要与核心不变式未受损确认。", target_round),
  }, "\n")

  state.record_event(st, "rework", string.format("%s round %d -> %d locked-checklist convergence rework (%d approved fixes, mode=%s)", task_id, round, target_round, #approved_fixes, tostring(arb_data.review_mode)), { task_id = task_id })
  state.save(rdir, st)
  dispatch_code(ctx, task_id, locked_rework_brief, task.code_role)
end

local function add_unique_warning(st, msg)
  st.warnings = st.warnings or {}
  for _, existing in ipairs(st.warnings) do
    if existing == msg then return end
  end
  st.warnings[#st.warnings + 1] = msg
end

local function build_summary_prompt(cfg, rdir, st)
  local stats = dag.completion_stats(st)
  local lines = {
    string.format("Generate the final Markdown acceptance report for run %s.", tostring(st.run_id)),
    string.format("State file: `%s`", state.state_path(rdir)),
    string.format("Spec: `%s`", tostring(st.spec_path or "")),
    string.format("Clone dir: `%s`", tostring(st.clone_dir or "")),
    string.format("Branch: `%s`", tostring(st.branch or "")),
    string.format("Task completion: %d done, %d skipped, %d total.", stats.done, stats.skipped, stats.total),
  }

  local acc = type(st.acceptance) == "table" and st.acceptance or nil
  if not acc or acc.status == "not_configured" then
    lines[#lines + 1] = "Full acceptance test status: 未配置全量测试 (project.toml 未设置 test_cmd). Explicitly state 「未配置全量测试」 in the report."
  elseif acc.ok == true then
    lines[#lines + 1] = string.format(
      "Full acceptance test status: PASSED (cmd=`%s`, exit=%s, branch_sha=%s, log=`%s`).",
      tostring(acc.cmd or ""),
      tostring(acc.exit_code or 0),
      tostring(acc.branch_sha or ""),
      tostring(acc.log_path or "")
    )
  else
    lines[#lines + 1] = string.format(
      "Full acceptance test status: FAILED/ERROR (status=%s, exit=%s, timed_out=%s, cmd=`%s`, error=%s, log=`%s`), explicitly ACCEPTED by user to continue delivery. Clearly record this accepted exception in the report.",
      tostring(acc.status or "failed"),
      tostring(acc.exit_code or "-"),
      tostring(acc.timed_out == true),
      tostring(acc.cmd or "-"),
      tostring(acc.error or "-"),
      tostring(acc.log_path or "-")
    )
  end

  if stats.skipped > 0 then
    lines[#lines + 1] = string.format(
      "Delivery scope: 部分交付 (partial delivery: %d/%d done, %d skipped: %s). User explicitly accepted partial delivery; clearly highlight partial delivery and skipped tasks in the report.",
      stats.done, stats.total, stats.skipped, table.concat(stats.skipped_ids, ", ")
    )
  end

  local accepted_notes = delivery.format_acceptance_records(st)
  if #accepted_notes > 0 then
    lines[#lines + 1] = "User-accepted delivery exceptions (record all in report): " .. table.concat(accepted_notes, "; ")
  end

  local will_auto_push = (cfg and cfg.settings and cfg.settings.auto_push_back_on_complete == true)
  if will_auto_push then
    lines[#lines + 1] = "Push-back mode: auto_push_back_on_complete=true (the orchestrator will automatically push the local demand branch to the local origin repo after archiving this summary; do NOT tell the user to run Accept & Push Branch Back — instead provide origin merge & cleanup instructions)."
  else
    lines[#lines + 1] = "Push-back mode: auto_push_back_on_complete=false (the orchestrator will NOT auto-push; instruct the user to review this summary and run `wf push-back` or `wf` -> `Accept & Push Branch Back…` before merging)."
  end

  local arb_notes = {}
  for _, tid in ipairs(st.task_order or {}) do
    local t = st.tasks and st.tasks[tid]
    if t and t.arbiter_intervened then
      arb_notes[#arb_notes + 1] = string.format(
        "%s (decision=%s, mode=%s, report=`%s`%s)",
        tid,
        tostring(t.arbiter_decision or "-"),
        tostring(t.arbiter_review_mode or "-"),
        tostring(t.arbiter_report_path or ""),
        t.arbiter_ratchet_suggestion and (", ratchet=" .. tostring(t.arbiter_ratchet_suggestion)) or ""
      )
    end
  end
  if #arb_notes > 0 then
    lines[#lines + 1] = "Arbiter anti-scope-creep interventions (summarize sealed scope-creep items & include Review-to-Lint ratchet suggestions in report): " .. table.concat(arb_notes, "; ")
  end

  lines[#lines + 1] = "Include task matrix, verification evidence, ALL rejected review findings with reasons, scope drift, lockfile changes, user-accepted exceptions (if any), and merge recommendations matching the push-back mode above."
  return table.concat(lines, "\n")
end

local function reload_disk_state_or_abort(ctx, context_label)
  local disk_st, derr = state.load(ctx.rdir)
  if not disk_st then
    ctx._abort_reconcile_save = true
    local smsg = string.format("%s读取 state.json 失败，已中止本轮处理: %s", tostring(context_label or ""), tostring(derr))
    add_unique_warning(ctx.st, smsg)
    handoff.append_live_feed(ctx.rdir, "state_load_error", smsg)
    return nil, derr
  end
  state.merge_control_updates(disk_st, ctx.st)
  return disk_st, nil
end

local function save_existing_state(ctx, opts)
  opts = opts and util.deepcopy(opts) or {}
  opts.require_existing = true
  opts.require_lock = true
  local ok, err, extra = state.save(ctx.rdir, ctx.st, opts)
  if not ok and not (extra and extra.conflict and not extra.read_error) then
    ctx._abort_reconcile_save = true
    local smsg = "保存 state.json 失败（文件缺失、损坏或锁失败），已中止本轮处理: " .. tostring(err)
    add_unique_warning(ctx.st, smsg)
    handoff.append_live_feed(ctx.rdir, "state_save_error", smsg)
  end
  return ok, err, extra
end

local function complete_pushed_delivery(ctx, target_sha, recovered)
  local cfg, st, rdir = ctx.cfg, ctx.st, ctx.rdir
  local prev_stage = st.stage
  local prev_pushed = st.pushed_back
  local prev_pushed_sha = st.pushed_sha
  local prev_pending_sha = st.pending_push_sha
  local prev_pending_token = st.pending_push_token
  local prev_pending_owner = st.pending_push_owner
  local prev_landed_sha = st.landed_push_sha
  local prev_completed = st.completed_epoch
  local prev_notify = st.pending_completion_notify

  st.pushed_back = true
  st.pushed_sha = target_sha
  st.pending_push_sha = nil
  st.pending_push_token = nil
  st.pending_push_owner = nil
  st.landed_push_sha = nil
  st.completed_epoch = st.completed_epoch or now_epoch(ctx)
  st.stage = "done"
  state.clear_waiting(st)

  local stats = dag.completion_stats(st)
  local partial_note = stats.skipped > 0
    and string.format(" (partial delivery: %d/%d done, %d skipped)", stats.done, stats.total, stats.skipped)
    or ""
  local notify_key = "done:" .. tostring(st.branch or st.run_id or "")
  if st.session_id and st.discuss_block_id and cfg.settings and cfg.settings.notify_conductor_on_gate ~= false and cfg.settings.auto_prompt_on_complete ~= false and st.last_conductor_notify_key ~= notify_key then
    st.pending_completion_notify = true
  end

  local control_changed = nil
  local ok_save, err_save = state.save(rdir, st, {
    require_lock = true,
    before_write = function(merged_st, disk_st, _merged)
      disk_st.busy_seconds = math.max(tonumber(disk_st.busy_seconds) or 0, tonumber(merged_st.busy_seconds) or 0)
      if disk_st.stage == "done" and disk_st.pushed_back == true then
        disk_st.pushed_sha = disk_st.pushed_sha or target_sha
        disk_st.pending_push_sha = nil
        disk_st.pending_push_token = nil
        disk_st.pending_push_owner = nil
        disk_st.landed_push_sha = nil
        return true, nil, disk_st
      end
      local ok_fin, fin_reasons = delivery.can_finalize_landed_push(cfg, rdir, disk_st, target_sha)
      if not ok_fin then
        control_changed = {
          stage = disk_st.stage,
          freeze_dispatch = disk_st.freeze_dispatch,
          reasons = fin_reasons or {},
        }
        if disk_st.pending_push_sha == target_sha then
          disk_st.pending_push_sha = nil
          disk_st.pending_push_token = nil
          disk_st.pending_push_owner = nil
        end
        disk_st.landed_push_sha = target_sha
        state.record_event(
          disk_st,
          "push_landed_control_changed",
          string.format(
            "branch %s (%s) already landed on origin_repo, but concurrent control state prevented marking done: %s",
            tostring(disk_st.branch),
            tostring(target_sha):sub(1, 12),
            table.concat(fin_reasons or {}, "; ")
          )
        )
        return true, nil, disk_st
      end

      local dstats = dag.completion_stats(disk_st)
      local dpartial = dstats.skipped > 0
        and string.format(" (partial delivery: %d/%d done, %d skipped)", dstats.done, dstats.total, dstats.skipped)
        or ""
      local ev_msg = recovered
        and string.format("recovered already-pushed branch %s (%s) on origin repo %s%s", tostring(disk_st.branch), tostring(target_sha):sub(1, 12), tostring(disk_st.origin_repo), dpartial)
        or string.format("auto-pushed branch %s (%s) to origin repo %s%s", tostring(disk_st.branch), tostring(target_sha):sub(1, 12), tostring(disk_st.origin_repo), dpartial)

      disk_st.pushed_back = true
      disk_st.pushed_sha = target_sha
      disk_st.pending_push_sha = nil
      disk_st.pending_push_token = nil
      disk_st.pending_push_owner = nil
      disk_st.landed_push_sha = nil
      disk_st.completed_epoch = disk_st.completed_epoch or now_epoch(ctx)
      disk_st.stage = "done"
      state.clear_waiting(disk_st)
      state.record_event(disk_st, "pushed_back", ev_msg)
      local dnotify_key = "done:" .. tostring(disk_st.branch or disk_st.run_id or "")
      if disk_st.session_id and disk_st.discuss_block_id and cfg.settings and cfg.settings.notify_conductor_on_gate ~= false and cfg.settings.auto_prompt_on_complete ~= false and disk_st.last_conductor_notify_key ~= dnotify_key then
        disk_st.pending_completion_notify = true
      end
      return true, nil, disk_st
    end,
  })
  if not ok_save then
    -- Restore in-memory pre-done markers so next tick/restart retries persisting `done`
    -- via pending_push_sha reconciliation without executing git push again.
    st.stage = prev_stage or "summary"
    st.pushed_back = prev_pushed
    st.pushed_sha = prev_pushed_sha
    st.pending_push_sha = target_sha or prev_pending_sha
    st.pending_push_token = prev_pending_token
    st.pending_push_owner = prev_pending_owner
    st.landed_push_sha = prev_landed_sha
    st.completed_epoch = prev_completed
    st.pending_completion_notify = prev_notify
    local smsg = "推回已成功但保存 done 状态失败，将在下次轮询/重启自动补全: " .. tostring(err_save)
    add_unique_warning(st, smsg)
    handoff.append_live_feed(rdir, "state_save_error", smsg)
    return false, err_save
  end

  if control_changed then
    handoff.append_live_feed(
      rdir,
      "push_landed_control_changed",
      string.format("branch %s (%s) landed on origin_repo; kept control state (%s)", tostring(st.branch), tostring(target_sha):sub(1, 12), tostring(st.stage))
    )
    return false, "control_changed"
  end

  handoff.append_live_feed(rdir, "done", "branch " .. tostring(st.branch) .. " pushed to local origin repo" .. partial_note)
  if st.pending_completion_notify then
    pcall(handoff.notify_conductor_completion, cfg, rdir, st)
  end
  return true
end

-- Reconcile any persisted pending_push_sha reservation:
-- 1) If refs/heads/<st.branch> on origin_repo already equals pending_push_sha, finalize `done`
--    (or record landed_push_sha if concurrent control changes invalidated delivery) without re-pushing.
-- 2) If origin_repo has NOT received pending_push_sha and the reservation owner process is confirmed
--    dead or expired (stale), atomically release the stale reservation so delivery can re-verify and proceed.
local function reconcile_pending_push(ctx)
  local cfg, st, rdir = ctx.cfg, ctx.st, ctx.rdir
  if type(st) ~= "table" or st.pushed_back == true or st.stage == "done" or st.stage == "aborted" then
    return false
  end
  if st.is_git == false or type(st.pending_push_sha) ~= "string" or st.pending_push_sha == "" then
    return false
  end
  if type(st.origin_repo) ~= "string" or st.origin_repo == "" or type(st.branch) ~= "string" or st.branch == "" then
    return false
  end
  local pending_sha = st.pending_push_sha
  local pending_token = st.pending_push_token
  local orig_sha = git.ref_sha(st.origin_repo, "refs/heads/" .. st.branch)
  if orig_sha and orig_sha == pending_sha then
    local ok_fin = complete_pushed_delivery(ctx, pending_sha, true)
    return ok_fin == true
  end

  local now_ts = now_epoch(ctx)
  local pinfo = delivery.inspect_pending_push(cfg, st, now_ts)
  if pinfo.stale then
    local landed_during_lock = false
    local ok_rel, _err_rel, extra_rel = save_existing_state(ctx, {
      before_write = function(_m, disk_cur)
        if disk_cur.stage == "aborted" or disk_cur.stage == "done" or disk_cur.pushed_back == true then
          return false, "terminal state"
        end
        if disk_cur.pending_push_sha ~= pending_sha or disk_cur.pending_push_token ~= pending_token then
          return false, "pending push changed concurrently"
        end
        local cur_orig = disk_cur.origin_repo and disk_cur.branch
          and git.ref_sha(disk_cur.origin_repo, "refs/heads/" .. disk_cur.branch)
          or nil
        if cur_orig and cur_orig == pending_sha then
          landed_during_lock = true
          return false, "pending push landed concurrently"
        end
        local cur_pinfo = delivery.inspect_pending_push(cfg, disk_cur, now_ts)
        if not cur_pinfo.stale then
          return false, "pending push is active"
        end
        disk_cur.pending_push_sha = nil
        disk_cur.pending_push_token = nil
        disk_cur.pending_push_owner = nil
        if disk_cur.waiting_human and disk_cur.waiting_kind == "stalled" then
          state.clear_waiting(disk_cur)
        end
        state.record_event(
          disk_cur,
          "stale_push_released",
          string.format("released stale pending_push_sha (%s): %s", pending_sha:sub(1, 12), tostring(cur_pinfo.reason))
        )
        return true, nil, disk_cur
      end,
    })
    if landed_during_lock then
      local ok_fin = complete_pushed_delivery(ctx, pending_sha, true)
      return ok_fin == true
    end
    if ok_rel then
      handoff.append_live_feed(
        rdir,
        "stale_push_released",
        string.format("released stale push reservation %s (%s)", pending_sha:sub(1, 12), tostring(pinfo.reason))
      )
    elseif extra_rel and extra_rel.read_error then
      return false
    end
  end
  return false
end

local function set_delivery_block_waiting(ctx, reasons, detail)
  local st, rdir = ctx.st, ctx.rdir
  local codes = (detail and detail.codes) or {}
  local wk, wopts
  if codes.nothing_delivered then
    wk, wopts = "nothing_delivered", { "retry", "abort" }
  elseif codes.partial_delivery then
    wk, wopts = "partial_delivery", { "retry", "accept", "abort" }
  elseif codes.acceptance_failed then
    local is_branch_err = type(st.acceptance) == "table" and st.acceptance.status == "branch_error"
    wk, wopts = "acceptance_failed", is_branch_err and { "retry", "abort" } or { "retry", "accept", "abort" }
  elseif codes.summary_missing then
    wk, wopts = "summary_failed", { "retry", "accept", "abort" }
  elseif codes.conductor_paused then
    wk, wopts = "conductor_quota", { "resume_conductor", "abort" }
  elseif codes.freeze_dispatch then
    wk, wopts = "spec_change", { "unfreeze", "abort" }
  else
    wk, wopts = "delivery_blocked", { "retry", "abort" }
  end
  local msg = "不满足交付条件: " .. table.concat(reasons or {}, "; ")
  state.set_waiting(st, wk, msg, wopts, nil)
  handoff.append_live_feed(rdir, wk, msg)
  save_existing_state(ctx, {
    before_write = function(merged_st, disk_cur)
      if disk_cur.stage == "aborted" or disk_cur.stage == "done" or disk_cur.pushed_back == true then
        return false, "terminal state"
      end
      return true, nil, merged_st
    end,
  })
end

local function finalize_delivery(ctx)
  local cfg, st, rdir = ctx.cfg, ctx.st, ctx.rdir
  if not reload_disk_state_or_abort(ctx, "finalize_delivery ") then
    return false
  end
  if st.stage == "aborted" or st.stage == "done" then
    return false
  end

  if reconcile_pending_push(ctx) then
    return st.stage == "done"
  end
  if ctx._abort_reconcile_save then
    return false
  end

  local ok_del, reasons, detail = delivery.check(cfg, rdir, st, { now_epoch = now_epoch(ctx) })
  if not ok_del then
    if detail and detail.codes and detail.codes.push_in_progress then
      -- Another live push-back caller already reserved this push; defer without clobbering state.
      return false
    end
    set_delivery_block_waiting(ctx, reasons, detail)
    return false
  end

  local target_sha = detail and detail.target_sha
  -- Auto push-back depends ONLY on auto_push_back_on_complete (decoupled from auto_prompt_on_complete)
  local want_auto_push = cfg.settings and cfg.settings.auto_push_back_on_complete == true
  local push_fail_warning = nil

  if want_auto_push and st.is_git ~= false and st.cloned and st.clone_dir then
    if type(target_sha) ~= "string" or target_sha == "" then
      local msg = "不满足交付条件: 无法确定已核验的推回目标提交 SHA"
      state.set_waiting(st, "delivery_blocked", msg, { "retry", "abort" }, nil)
      handoff.append_live_feed(rdir, "delivery_blocked", msg)
      save_existing_state(ctx)
      return false
    end
    if type(st.origin_repo) ~= "string" or util.trim(st.origin_repo) == "" then
      local msg = "不满足交付条件: 缺少有效的原仓库路径 (origin_repo)"
      state.set_waiting(st, "delivery_blocked", msg, { "retry", "abort" }, nil)
      handoff.append_live_feed(rdir, "delivery_blocked", msg)
      save_existing_state(ctx)
      return false
    end

    -- If the exact verified target_sha already landed on origin_repo from a prior interrupted/frozen push,
    -- finalize cleanly without invoking git push a second time.
    if st.landed_push_sha == target_sha then
      local already_orig_sha = git.ref_sha(st.origin_repo, "refs/heads/" .. st.branch)
      if already_orig_sha and already_orig_sha == target_sha then
        return complete_pushed_delivery(ctx, target_sha, true)
      end
    end

    -- Persist pending_push_sha + pending_push_token + pending_push_owner BEFORE pushing under write lock,
    -- requiring valid existing disk state and re-verifying delivery.check on disk_st!
    local now_ts = now_epoch(ctx)
    local push_token = delivery.new_push_token("daemon")
    local push_owner = delivery.make_push_owner("daemon", now_ts)
    st.pending_push_sha = target_sha
    st.pending_push_token = push_token
    st.pending_push_owner = push_owner
    local recheck_blocked = nil
    local ok_pre, err_pre, _extra_pre = state.save(rdir, st, {
      require_lock = true,
      before_write = function(merged_st, disk_cur, _merged)
        if disk_cur.stage == "aborted" or disk_cur.stage == "done" or disk_cur.pushed_back == true then
          recheck_blocked = { terminal = true, stage = disk_cur.stage }
          return false, "control state changed to " .. tostring(disk_cur.stage)
        end
        if type(disk_cur.pending_push_sha) == "string" and disk_cur.pending_push_sha ~= "" then
          local cur_pinfo = delivery.inspect_pending_push(cfg, disk_cur, now_ts)
          if cur_pinfo.active then
            recheck_blocked = { push_in_progress = true }
            return false, "another push-back is already in progress"
          end
          local cur_orig = disk_cur.origin_repo and disk_cur.branch
            and git.ref_sha(disk_cur.origin_repo, "refs/heads/" .. disk_cur.branch)
            or nil
          if cur_orig and cur_orig == disk_cur.pending_push_sha then
            recheck_blocked = { landed = true }
            return false, "prior pending push already landed on origin_repo"
          end
        end
        local ok2, r2, d2 = delivery.check(cfg, rdir, disk_cur, { ignore_pending_push = true, now_epoch = now_ts })
        if not ok2 or not d2 or d2.target_sha ~= target_sha then
          recheck_blocked = { reasons = r2 or { "交付前控制状态或目标提交已变更" }, detail = d2 or {} }
          return false, "delivery check invalidated by concurrent control update"
        end
        disk_cur.busy_seconds = math.max(tonumber(disk_cur.busy_seconds) or 0, tonumber(merged_st.busy_seconds) or 0)
        disk_cur.pending_push_sha = target_sha
        disk_cur.pending_push_token = push_token
        disk_cur.pending_push_owner = push_owner
        return true, nil, disk_cur
      end,
    })
    if not ok_pre then
      st.pending_push_sha = nil
      st.pending_push_token = nil
      st.pending_push_owner = nil
      if recheck_blocked then
        if recheck_blocked.landed then
          return reconcile_pending_push(ctx)
        end
        if recheck_blocked.terminal or recheck_blocked.push_in_progress then
          return st.stage == "done"
        end
        local codes2 = (recheck_blocked.detail and recheck_blocked.detail.codes) or {}
        if codes2.unfinished_tasks and not st.freeze_dispatch and not st.conductor_paused then
          st.stage = "working"
          state.clear_waiting(st)
          save_existing_state(ctx)
        elseif not st.waiting_human then
          set_delivery_block_waiting(ctx, recheck_blocked.reasons, recheck_blocked.detail)
        end
        return false
      end
      -- Conditional save failed due to missing/unreadable/corrupt state.json or lock/write error:
      -- abort any further unconditional saves in this reconcile tick so stale memory cannot overwrite disk!
      ctx._abort_reconcile_save = true
      local smsg = "推回前保存 state.json 失败，已中止推回: " .. tostring(err_pre)
      add_unique_warning(st, smsg)
      handoff.append_live_feed(rdir, "state_save_error", smsg)
      return false
    end

    local function release_own_pending_push()
      local ok_rel = state.save(rdir, st, {
        require_lock = true,
        before_write = function(_m, disk_cur)
          if disk_cur.pending_push_token == push_token or (disk_cur.pending_push_token == nil and disk_cur.pending_push_sha == target_sha) then
            disk_cur.pending_push_sha = nil
            disk_cur.pending_push_token = nil
            disk_cur.pending_push_owner = nil
          end
          return true, nil, disk_cur
        end,
      })
      if not ok_rel then
        st.pending_push_sha = nil
        st.pending_push_token = nil
        st.pending_push_owner = nil
      end
    end

    -- Re-read authoritative disk state immediately before calling git push so any concurrent
    -- freeze/abort/CR/plan update that arrived right after pre-push save cancels git push cleanly.
    local fresh_st, fresh_err = state.load(rdir)
    if not fresh_st then
      ctx._abort_reconcile_save = true
      local smsg = "推回前重读 state.json 失败，已中止推回: " .. tostring(fresh_err)
      add_unique_warning(st, smsg)
      handoff.append_live_feed(rdir, "state_save_error", smsg)
      return false
    end
    if fresh_st.stage == "aborted" or fresh_st.stage == "done" or fresh_st.pushed_back == true then
      release_own_pending_push()
      local latest = state.load(rdir)
      if latest then state.merge_control_updates(latest, st) end
      return st.stage == "done"
    end
    if fresh_st.pending_push_sha ~= target_sha or fresh_st.pending_push_token ~= push_token then
      state.merge_control_updates(fresh_st, st)
      return false
    end
    local ok_f, r_f, d_f = delivery.check(cfg, rdir, fresh_st, { ignore_pending_push = true, now_epoch = now_epoch(ctx) })
    if not ok_f or not d_f or d_f.target_sha ~= target_sha then
      release_own_pending_push()
      local latest = state.load(rdir)
      if latest then state.merge_control_updates(latest, st) end
      local codes_f = (d_f and d_f.codes) or {}
      if codes_f.unfinished_tasks and not st.freeze_dispatch and not st.conductor_paused then
        st.stage = "working"
        state.clear_waiting(st)
        save_existing_state(ctx)
      elseif not st.waiting_human and not st.freeze_dispatch and not st.conductor_paused and st.stage ~= "aborted" then
        set_delivery_block_waiting(ctx, r_f or { "交付前控制状态或目标提交已变更" }, d_f or {})
      end
      return false
    end

    local pb_ok, pb_err = git.push_back_to_origin(st.clone_dir, st.branch, target_sha, st.origin_repo)
    local orig_sha = st.origin_repo and git.ref_sha(st.origin_repo, "refs/heads/" .. st.branch) or nil
    if pb_ok and orig_sha == target_sha then
      return complete_pushed_delivery(ctx, target_sha, false)
    elseif not pb_ok and orig_sha == target_sha then
      return complete_pushed_delivery(ctx, target_sha, true)
    else
      local fail_reason = pb_ok
        and string.format(
          "push-back verification failed: origin_repo refs/heads/%s is %s (expected %s)",
          tostring(st.branch), tostring(orig_sha), tostring(target_sha)
        )
        or tostring(pb_err)
      release_own_pending_push()
      -- Re-verify latest disk control state after push failure so a concurrent abort,
      -- freeze, or newly added task is NEVER overwritten back to summary/acceptance!
      if not reload_disk_state_or_abort(ctx, "post-push-failure ") then
        return false
      end
      if st.stage == "aborted" or st.stage == "done" or st.pushed_back == true then
        return st.stage == "done"
      end
      local ok_after, r_after, d_after = delivery.check(cfg, rdir, st, { now_epoch = now_epoch(ctx) })
      if not ok_after then
        local codes_a = (d_after and d_after.codes) or {}
        if codes_a.push_in_progress then
          return false
        end
        if codes_a.unfinished_tasks and not st.freeze_dispatch and not st.conductor_paused then
          st.stage = "working"
          if not st.waiting_human then
            state.clear_waiting(st)
          end
          save_existing_state(ctx)
          return false
        end
        if st.freeze_dispatch or st.conductor_paused or st.waiting_human then
          return false
        end
        set_delivery_block_waiting(ctx, r_after, d_after)
        return false
      end
      push_fail_warning = "auto push-back failed: " .. fail_reason
    end
  end

  local summary_hint = st.summary_path or util.join_path(st.docs_dir or ("docs/" .. st.work), "03-summary.md")
  local stats = dag.completion_stats(st)
  local scope_prefix = stats.skipped > 0
    and string.format(
      "Partial delivery ready (%d/%d done, %d skipped: %s)",
      stats.done, stats.total, stats.skipped, table.concat(stats.skipped_ids, ", ")
    )
    or "All tasks completed"
  local accept_msg = delivery.has_valid_summary(st)
    and (scope_prefix .. "; review " .. tostring(summary_hint) .. " and approve push-back/merge")
    or (scope_prefix .. " (missing summary accepted by user); approve push-back/merge")

  local accept_aborted = false
  local ok_acc_save = save_existing_state(ctx, {
    before_write = function(merged_st, disk_cur)
      if disk_cur.stage == "aborted" or disk_cur.stage == "done" or disk_cur.pushed_back == true then
        accept_aborted = true
        return false, "control state changed to " .. tostring(disk_cur.stage)
      end
      local ok_cur = delivery.check(cfg, rdir, disk_cur, { now_epoch = now_epoch(ctx) })
      if not ok_cur then
        accept_aborted = true
        return false, "delivery check no longer satisfied before entering acceptance wait"
      end
      disk_cur.busy_seconds = math.max(tonumber(disk_cur.busy_seconds) or 0, tonumber(merged_st.busy_seconds) or 0)
      if push_fail_warning then
        add_unique_warning(disk_cur, push_fail_warning)
      end
      disk_cur.stage = "summary"
      state.set_waiting(disk_cur, "acceptance", accept_msg, { "abort" }, nil)
      return true, nil, disk_cur
    end,
  })
  if not ok_acc_save then
    if accept_aborted then
      local latest = state.load(rdir)
      if latest then state.merge_control_updates(latest, st) end
    end
    return false
  end

  -- Only pop modal UI picker if interactive Discuss Conductor is unavailable;
  -- share the exact same persisted `last_fallback_alert_key` as `handoff.notify_conductor_if_needed`
  -- so the end-of-tick notification pass and subsequent daemon restarts NEVER pop a duplicate alert!
  if not handoff.is_discuss_alive(st) then
    handoff.trigger_direct_user_alert(cfg, rdir, st, "nodiscuss:acceptance:" .. tostring(st.summary_path or "done"))
  end
  return true
end

local function handle_summary_done(ctx, run_rec, parsed_out)
  -- Backwards-compatible 2-arg call support: handle_summary_done(ctx, parsed_out)
  if parsed_out == nil and type(run_rec) == "table" and run_rec.phase == nil and (run_rec.text ~= nil or run_rec.ok ~= nil) then
    parsed_out = run_rec
    run_rec = nil
  end
  local cfg, st, rdir = ctx.cfg, ctx.st, ctx.rdir
  if not reload_disk_state_or_abort(ctx, "handle_summary_done ") then
    return
  end
  if st.stage == "aborted" or st.stage == "done" or st.pushed_back == true then
    return
  end

  local summary_rel = util.join_path(st.docs_dir or ("docs/" .. st.work), "03-summary.md")
  local summary_abs = util.join_path(st.clone_dir, summary_rel)
  local archive_summary = util.join_path(rdir, "03-summary.md")
  local finished_key = run_rec and run_rec._run_key or nil

  local function fail_summary(reason)
    local attempt = tonumber(run_rec and run_rec.attempt) or 1
    local blocked_terminal = false
    if attempt < 2 then
      local ok_fs = save_existing_state(ctx, {
        before_write = function(merged_st, disk_cur)
          if disk_cur.stage == "aborted" or disk_cur.stage == "done" or disk_cur.pushed_back == true then
            blocked_terminal = true
            return false, "control state changed to " .. tostring(disk_cur.stage)
          end
          disk_cur.busy_seconds = math.max(tonumber(disk_cur.busy_seconds) or 0, tonumber(merged_st.busy_seconds) or 0)
          if finished_key and type(disk_cur.active_runs) == "table" then
            disk_cur.active_runs[finished_key] = nil
          end
          disk_cur.summary_path = nil
          disk_cur.stage = "summary"
          state.record_event(disk_cur, "transient_retry", string.format("summary failed (%s); auto-retrying attempt 2/2", tostring(reason)))
          return true, nil, disk_cur
        end,
      })
      if not ok_fs then
        if blocked_terminal then
          local latest = state.load(rdir)
          if latest then state.merge_control_updates(latest, st) end
        end
        return
      end
      handoff.append_live_feed(rdir, "transient_retry", string.format("retrying summary attempt 2/2: %s", tostring(reason)))
      spawn_wrapped_run(ctx, {
        role = (run_rec and run_rec.role) or "summary",
        phase = "summary",
        round = (run_rec and run_rec.round) or 1,
        attempt = attempt + 1,
        cwd = (run_rec and run_rec.cwd) or st.clone_dir,
        access = "read-only",
        prompt = (run_rec and run_rec.prompt) or build_summary_prompt(cfg, rdir, st),
      })
      return
    end
    local msg = "汇总报告生成/归档失败: " .. tostring(reason)
    local ok_fs2 = save_existing_state(ctx, {
      before_write = function(merged_st, disk_cur)
        if disk_cur.stage == "aborted" or disk_cur.stage == "done" or disk_cur.pushed_back == true then
          blocked_terminal = true
          return false, "control state changed to " .. tostring(disk_cur.stage)
        end
        disk_cur.busy_seconds = math.max(tonumber(disk_cur.busy_seconds) or 0, tonumber(merged_st.busy_seconds) or 0)
        if finished_key and type(disk_cur.active_runs) == "table" then
          disk_cur.active_runs[finished_key] = nil
        end
        disk_cur.summary_path = nil
        disk_cur.stage = "summary"
        state.set_waiting(disk_cur, "summary_failed", msg, { "retry", "accept", "abort" }, nil)
        return true, nil, disk_cur
      end,
    })
    if ok_fs2 then
      handoff.append_live_feed(rdir, "summary_failed", msg)
    elseif blocked_terminal then
      local latest = state.load(rdir)
      if latest then state.merge_control_updates(latest, st) end
    end
  end

  local raw_text = parsed_out and parsed_out.text
  if type(raw_text) ~= "string" or util.trim(raw_text) == "" then
    return fail_summary("汇总正文为空")
  end

  local clean_summary = delivery.ensure_summary_audit_sections(st, raw_text)
  if clean_summary == "" then
    return fail_summary("汇总正文去空白后为空")
  end

  if st.is_git ~= false and st.cloned and st.clone_dir then
    local chk, chk_err = git.check_checked_out_branch(st.clone_dir, st.branch)
    if not chk then
      return fail_summary("提交汇总前工作树分支校验失败: " .. tostring(chk_err))
    end
  end

  local ok_w1, err_w1 = util.atomic_write(summary_abs, clean_summary)
  if not ok_w1 then
    return fail_summary("写入 clone 汇总文件失败: " .. tostring(err_w1))
  end

  local ok_w2, err_w2 = util.atomic_write(archive_summary, clean_summary)
  if not ok_w2 then
    return fail_summary("写入缓存汇总文件失败: " .. tostring(err_w2))
  end

  local csha, cerr = git.commit_files_in_clone(st.clone_dir, { summary_rel }, "docs: add workflow acceptance summary")
  if not csha then
    return fail_summary("提交汇总文件失败: " .. tostring(cerr))
  end

  local resolved_summary_path = util.file_exists(archive_summary) and archive_summary or summary_abs
  local sum_terminal = false
  local ok_sum_save = save_existing_state(ctx, {
    before_write = function(merged_st, disk_cur)
      if disk_cur.stage == "aborted" or disk_cur.stage == "done" or disk_cur.pushed_back == true then
        sum_terminal = true
        return false, "control state changed to " .. tostring(disk_cur.stage)
      end
      disk_cur.busy_seconds = math.max(tonumber(disk_cur.busy_seconds) or 0, tonumber(merged_st.busy_seconds) or 0)
      if finished_key and type(disk_cur.active_runs) == "table" then
        disk_cur.active_runs[finished_key] = nil
      end
      disk_cur.summary_path = resolved_summary_path
      if disk_cur.stage ~= "working" or dag.all_done(disk_cur) then
        disk_cur.stage = "summary"
      end
      return true, nil, disk_cur
    end,
  })
  if not ok_sum_save then
    if sum_terminal then
      local latest = state.load(rdir)
      if latest then state.merge_control_updates(latest, st) end
    end
    return
  end

  if st.stage == "summary" then
    finalize_delivery(ctx)
  end
end

local function handle_run_finished(ctx, run_key, meta)
  local cfg, st, rdir = ctx.cfg, ctx.st, ctx.rdir
  -- Sync latest control-plane state so preemption markers, aborts, and conductor overrides are visible;
  -- abort cleanly if state.json is missing or corrupt rather than overwriting it from stale memory.
  if not reload_disk_state_or_abort(ctx, "handle_run_finished ") then
    return
  end

  local run_rec = st.active_runs[run_key]
  if not run_rec then return end
  run_rec._run_key = run_key
  st.active_runs[run_key] = nil

  local should_close_worker = (not cfg.settings or cfg.settings.auto_close_finished_workers ~= false)
  if st.stage == "aborted" or st.stage == "done" then
    if run_rec.block_id and should_close_worker then
      pcall(rexc.close_block, st.session_id, run_rec.block_id)
    end
    return
  end

  -- If this was an old-conductor call (triage / summary / plan) preempted during a conductor switch,
  -- immediately re-dispatch it under the NEW conductor with zero round penalty!
  if run_rec.preempted_by_conductor_switch and run_rec.prompt then
    if (run_rec.phase == "review" or run_rec.phase == "triage") and run_rec.task_id and is_stale_contract(st.tasks[run_rec.task_id], run_rec.contract_version) then
      trigger_or_park_reverify(
        ctx,
        run_rec.task_id,
        string.format("%s preempted %s superseded by plan update; re-verifying", run_rec.task_id, tostring(run_rec.phase))
      )
      return
    end
    state.record_event(st, "conductor_takeover", string.format("re-dispatching preempted %s (%s) under new conductor", tostring(run_rec.role), tostring(run_rec.task_id or "RUN")))
    handoff.append_live_feed(rdir, "takeover", string.format("preempted old %s (%s) -> re-running with new conductor", tostring(run_rec.role), tostring(run_rec.task_id or "RUN")))
    state.save(rdir, st)
    spawn_wrapped_run(ctx, {
      task_id = run_rec.task_id,
      role = run_rec.role,
      phase = run_rec.phase,
      round = run_rec.round,
      cwd = run_rec.cwd,
      access = run_rec.access,
      prompt = run_rec.prompt,
      extra_add_dirs = run_rec.extra_add_dirs,
      contract_version = run_rec.contract_version,
    })
    return
  end

  local raw_log = util.read_file(run_rec.log_path or "") or ""
  -- Auto-close finished headless background blocks once their log & output file are safely read,
  -- controlled solely by auto_close_finished_workers (decoupled from auto_prompt_on_complete).
  local should_close_worker = (not cfg.settings or cfg.settings.auto_close_finished_workers ~= false)
  if run_rec.block_id and should_close_worker and st.waiting_kind ~= "blocked" then
    pcall(rexc.close_block, st.session_id, run_rec.block_id)
  end
  local parsed = agent.parse_output(run_rec.tool, raw_log, run_rec.out_file, run_rec.session_id)
  if parsed.session_id and run_rec.task_id and st.tasks[run_rec.task_id] then
    st.tasks[run_rec.task_id].last_session_id = parsed.session_id
  end
  if run_rec.task_id and st.tasks[run_rec.task_id] then
    local t = st.tasks[run_rec.task_id]
    t.run_history = t.run_history or {}
    t.run_history[#t.run_history + 1] = {
      phase = run_rec.phase,
      role = run_rec.role,
      round = run_rec.round,
      profile = run_rec.profile_name,
      tool = run_rec.tool,
      model = run_rec.model,
      exit_code = tonumber(meta and meta.exit_code) or -1,
      status = meta and meta.status or "unknown",
      ended_at = util.now_iso(),
    }
  end

  if (run_rec.phase == "review" or run_rec.phase == "triage") and run_rec.task_id and is_stale_contract(st.tasks[run_rec.task_id], run_rec.contract_version) then
    trigger_or_park_reverify(
      ctx,
      run_rec.task_id,
      string.format("%s %s run from stale contract v%s superseded by plan update", run_rec.task_id, tostring(run_rec.phase), tostring(run_rec.contract_version or "?"))
    )
    return
  end

  local exit_code = tonumber(meta and meta.exit_code) or -1
  local timed_out = meta and meta.timed_out == true
  local interrupted = meta and meta.interrupted == true
  local parse_failed = (parsed and parsed.ok == false)
  local is_quota, qpat, retry_after = agent.check_quota_text(cfg, run_rec.tool, raw_log)

  if exit_code ~= 0 or timed_out or interrupted or parse_failed then
    if is_quota then
      st.exhausted_profiles[run_rec.profile_name] = {
        at = util.now_iso(),
        reason = "matched quota pattern: " .. tostring(qpat),
        retry_after = retry_after,
      }
      -- 1) Conductor role hit quota (unless auto_fallback_conductor_quota explicitly enabled):
      --    soft-stop project, drain active healthy workers into awaiting_conductor, and LOCK conductor switching!
      if handoff.is_conductor_subrole(run_rec.role) and not (cfg.settings and cfg.settings.auto_fallback_conductor_quota == true) then
        st.conductor_paused = true
        st.conductor_profile_locked = run_rec.profile_name
        st.freeze_dispatch = true
        st.freeze_reason = string.format(
          "conductor '%s' (%s) exhausted quota%s — draining active workers, holding reports, switch locked until recovery",
          run_rec.profile_name, run_rec.tool, retry_after and (" (retry at " .. retry_after .. ")") or ""
        )
        if run_rec.task_id and st.tasks[run_rec.task_id] then
          local t = st.tasks[run_rec.task_id]
          t.status = "awaiting_conductor"
          t.awaiting_step = run_rec.phase or run_rec.role
          t.awaiting_round = run_rec.round or 1
          t.awaiting_prompt = run_rec.prompt
          t.awaiting_contract_version = run_rec.contract_version or (tonumber(t.contract_version) or 1)
          local tdir = state.task_dir(rdir, run_rec.task_id)
          local rnd = run_rec.round or 1
          st.pending_conductor_reports = st.pending_conductor_reports or {}
          st.pending_conductor_reports[#st.pending_conductor_reports + 1] = {
            task_id = run_rec.task_id,
            round = rnd,
            outcome = "awaiting_" .. tostring(run_rec.phase or run_rec.role),
            review_path = util.join_path(tdir, string.format("review-%d.json", rnd)),
            test_log = util.join_path(tdir, string.format("test-%d.log", rnd)),
            diff_path = util.join_path(tdir, string.format("diff-%d.patch", rnd)),
          }
        elseif run_rec.phase == "summary" then
          st.stage = "working"
        end
        state.set_waiting(st, "conductor_quota", st.freeze_reason, { "resume_conductor", "abort" }, nil)
        handoff.append_live_feed(rdir, "conductor_quota", st.freeze_reason)
        state.save(rdir, st)
        return
      end

      -- 2) Worker / Reviewer role hit quota: auto-switch to fallback chain with ZERO round penalty!
      if cfg.settings and cfg.settings.auto_fallback_on_quota then
        local fb = agent.next_fallback(cfg, st, run_rec.role, run_rec.profile_name)
        if fb then
          state.record_event(st, "quota_fallback", string.format("%s hit quota; auto-switching %s -> %s", tostring(run_rec.task_id or run_rec.role), run_rec.profile_name, fb))
          handoff.append_live_feed(rdir, "quota_fallback", string.format("%s (%s) -> %s", tostring(run_rec.task_id or "RUN"), run_rec.role, fb))
          state.save(rdir, st)
          if run_rec.task_id and run_rec.phase == "code" then
            dispatch_code(ctx, run_rec.task_id, "Retrying after quota exhaustion on " .. run_rec.profile_name, run_rec.role, { no_round_increment = true })
            return
          elseif run_rec.prompt then
            spawn_wrapped_run(ctx, {
              task_id = run_rec.task_id,
              role = run_rec.role,
              phase = run_rec.phase,
              round = run_rec.round,
              cwd = run_rec.cwd,
              access = run_rec.access,
              prompt = run_rec.prompt,
              extra_add_dirs = run_rec.extra_add_dirs,
              profile_name = fb,
              contract_version = run_rec.contract_version,
            })
            return
          end
        end
      end

      -- 3) Default strict policy (`auto_fallback_on_quota = false`) or all fallbacks exhausted:
      --    halt immediately without downgrading model or thinking effort, preserve worktree, and notify Conductor -> User!
      if run_rec.task_id and st.tasks[run_rec.task_id] then
        local wt_task = st.tasks[run_rec.task_id]
        wt_task.status = "waiting"
        wt_task.waiting_phase = run_rec.phase
        wt_task.waiting_role = run_rec.role
      end
      local prof_cfg = cfg.profiles and cfg.profiles[run_rec.profile_name]
      local effort_tag = (prof_cfg and prof_cfg.effort) and ("/" .. tostring(prof_cfg.effort)) or ""
      local wmsg = string.format(
        "Role '%s' model '%s' (%s/%s%s) exhausted quota on %s%s — halted without automatic downgrade; worktree preserved at %s",
        tostring(run_rec.role),
        tostring(run_rec.profile_name),
        tostring(run_rec.tool),
        tostring(run_rec.model),
        effort_tag,
        tostring(run_rec.task_id or run_rec.role),
        retry_after and (" (retry at " .. retry_after .. ")") or "",
        tostring(run_rec.cwd or "-")
      )
      handoff.append_live_feed(rdir, "worker_quota", wmsg)
      state.set_waiting(
        st,
        "quota",
        wmsg,
        { "fallback", "retry", "skip", "abort" },
        run_rec.task_id
      )
      state.save(rdir, st)
      return
    end

    -- Stepped non-blocking backoff self-healing for 0-token startup network/TLS blips
    -- (e.g. AGY `loadCodeAssist: EOF`, connection reset, TLS handshake timeout).
    -- Refunds the 0-token failed startup invocation and does NOT burn a coding round or idle busy_seconds!
    local is_net_blip, net_pat = agent.check_transient_network_error(run_rec.tool, raw_log)
    local backoff_delays = parse_backoff_schedule(cfg)
    local cur_net_retry = tonumber(run_rec.net_retry) or 0
    if not interrupted and not timed_out and is_net_blip then
      st.total_invocations = math.max(0, (tonumber(st.total_invocations) or 1) - 1)
      if run_rec.prompt and cur_net_retry < #backoff_delays then
        local next_net = cur_net_retry + 1
        local delay_sec = math.max(0, tonumber(backoff_delays[next_net]) or 15)
        local retry_at = now_epoch(ctx) + delay_sec
        st.pending_retries = type(st.pending_retries) == "table" and st.pending_retries or {}
        local rkey = tostring(run_rec.task_id or "RUN") .. ":" .. tostring(run_rec.phase or run_rec.role)
        st.pending_retries[rkey] = {
          retry_key = rkey,
          task_id = run_rec.task_id,
          role = run_rec.role,
          phase = run_rec.phase,
          round = run_rec.round,
          attempt = tonumber(run_rec.attempt) or 1,
          net_retry = next_net,
          max_net_retries = #backoff_delays,
          delay_seconds = delay_sec,
          retry_at = retry_at,
          cwd = run_rec.cwd,
          access = run_rec.access,
          prompt = run_rec.prompt,
          extra_add_dirs = run_rec.extra_add_dirs,
          contract_version = run_rec.contract_version,
          reason = tostring(net_pat),
        }
        if run_rec.task_id and st.tasks[run_rec.task_id] then
          local pt = st.tasks[run_rec.task_id]
          if run_rec.phase == "review" then
            pt.status = "reviewing"
          elseif run_rec.phase == "triage" then
            pt.status = "triaging"
          elseif run_rec.phase == "review_arbiter" then
            pt.status = "arbitrating"
          elseif run_rec.phase == "code" then
            pt.status = "working"
          end
        end
        local bmsg = string.format(
          "%s (%s) hit startup network blip (%s); backing off %ds before retry %d/%d",
          tostring(run_rec.role),
          tostring(run_rec.task_id or "RUN"),
          tostring(net_pat),
          delay_sec,
          next_net,
          #backoff_delays
        )
        state.record_event(st, "transient_backoff", bmsg, {
          task_id = run_rec.task_id,
          phase = run_rec.phase,
          net_retry = next_net,
          delay_seconds = delay_sec,
        })
        handoff.append_live_feed(rdir, "transient_backoff", bmsg)
        state.save(rdir, st)
        return
      end

      -- Exhausted all backoff tiers on a 0-token startup network handshake failure:
      -- NEVER enter `handle_task_failure` (which would burn a coding round, record a `thrashing`
      -- signature, or falsely trip `max_rounds`). Halt cleanly at `[error]` preserving `task.round`!
      local nmsg = string.format(
        "%s startup network unreachable after %d backoff retries (%s, exit=%d, log=%s)",
        tostring(run_rec.role),
        cur_net_retry,
        tostring(net_pat),
        exit_code,
        tostring(run_rec.log_path)
      )
      if run_rec.phase == "summary" then
        st.summary_path = nil
        st.stage = "summary"
        local smsg = "汇总报告生成失败(网络不可达): " .. nmsg
        state.set_waiting(st, "summary_failed", smsg, { "retry", "accept", "abort" }, nil)
        handoff.append_live_feed(rdir, "summary_failed", smsg)
        save_existing_state(ctx, {
          before_write = function(merged_st, disk_cur)
            if disk_cur.stage == "aborted" or disk_cur.stage == "done" or disk_cur.pushed_back == true then
              return false, "terminal state"
            end
            return true, nil, merged_st
          end,
        })
      else
        if run_rec.task_id and st.tasks[run_rec.task_id] then
          local et = st.tasks[run_rec.task_id]
          et.status = "waiting"
          et.waiting_phase = run_rec.phase
          et.waiting_role = run_rec.role
        end
        state.set_waiting(st, "error", nmsg, { "retry", "escalate", "skip", "abort" }, run_rec.task_id)
        handoff.append_live_feed(rdir, "network_halt", nmsg)
        state.save(rdir, st)
      end
      return
    end

    local kind = timed_out and "timeout"
      or (interrupted and "interrupted"
      or (exit_code ~= 0 and "crash" or "invalid_terminal"))
    local msg = string.format(
      "%s %s (exit=%d%s, log=%s)",
      run_rec.role,
      kind,
      exit_code,
      parse_failed and (", err=" .. tostring(parsed.error or "missing terminal result")) or "",
      tostring(run_rec.log_path)
    )
    if run_rec.task_id and run_rec.phase == "code" then
      local err_sig_src = parse_failed and tostring(parsed.error or util.tail_text(raw_log, 2000)) or util.tail_text(raw_log, 2000)
      handle_task_failure(ctx, run_rec.task_id, kind, msg, util.error_signature(err_sig_src))
    elseif not interrupted and (tonumber(run_rec.attempt) or 1) < 2 and run_rec.prompt then
      -- Automatic 1-time self-healing retry on transient review/triage/summary failure!
      state.record_event(st, "transient_retry", string.format("%s failed (%s, exit=%d); auto-retrying attempt 2/2", tostring(run_rec.role), kind, exit_code))
      handoff.append_live_feed(rdir, "transient_retry", string.format("retrying %s (%s) attempt 2/2", tostring(run_rec.role), tostring(run_rec.task_id or "RUN")))
      state.save(rdir, st)
      spawn_wrapped_run(ctx, {
        task_id = run_rec.task_id,
        role = run_rec.role,
        phase = run_rec.phase,
        round = run_rec.round,
        attempt = (tonumber(run_rec.attempt) or 1) + 1,
        cwd = run_rec.cwd,
        access = run_rec.access,
        prompt = run_rec.prompt,
        extra_add_dirs = run_rec.extra_add_dirs,
        contract_version = run_rec.contract_version,
      })
    else
      if run_rec.phase == "summary" then
        st.summary_path = nil
        st.stage = "summary"
        local smsg = "汇总报告生成失败: " .. msg
        state.set_waiting(st, "summary_failed", smsg, { "retry", "accept", "abort" }, nil)
        handoff.append_live_feed(rdir, "summary_failed", smsg)
        save_existing_state(ctx, {
          before_write = function(merged_st, disk_cur)
            if disk_cur.stage == "aborted" or disk_cur.stage == "done" or disk_cur.pushed_back == true then
              return false, "terminal state"
            end
            return true, nil, merged_st
          end,
        })
      else
        if run_rec.task_id and st.tasks[run_rec.task_id] then
          local et = st.tasks[run_rec.task_id]
          et.status = "waiting"
          et.waiting_phase = run_rec.phase
          et.waiting_role = run_rec.role
        end
        state.set_waiting(st, "error", msg, { "retry", "escalate", "skip", "abort" }, run_rec.task_id)
        state.save(rdir, st)
      end
    end
    return
  end

  if run_rec.phase == "code" then
    handle_code_done(ctx, run_rec)
  elseif run_rec.phase == "review" then
    handle_review_done(ctx, run_rec, parsed)
  elseif run_rec.phase == "triage" then
    handle_triage_done(ctx, run_rec, parsed)
  elseif run_rec.phase == "review_arbiter" then
    handle_review_arbiter_done(ctx, run_rec, parsed)
  elseif run_rec.phase == "summary" then
    handle_summary_done(ctx, run_rec, parsed)
  else
    state.save(rdir, st)
  end
end

function M.reconcile_once(ctx)
  local cfg, st, rdir = ctx.cfg, ctx.st, ctx.rdir
  ctx._abort_reconcile_save = nil
  -- Sync any external control-plane updates (override / CR / resume_conductor / resolve) immediately;
  -- abort cleanly if state.json is missing or corrupt rather than overwriting disk from stale memory.
  if not reload_disk_state_or_abort(ctx, "reconcile_once ") then
    return
  end
  -- Check any pending conductor handover ACK (closes old Discuss pane once ACK arrives)
  if st.pending_handover then
    handoff.reconcile_pending_handover(rdir, st)
  end
  if st.stage == "aborted" then
    return
  end
  if st.stage == "done" then
    if st.pending_completion_notify then
      pcall(handoff.notify_conductor_completion, cfg, rdir, st)
    end
    return
  end
  if st.is_git == false or not st.clone_dir or st.cloned == false then
    return
  end

  -- 1. Inspect all active runs FIRST (reading meta.json including ended_at) before accumulating busy_seconds
  local tick_now = now_epoch(ctx)
  local finished = {}
  local finished_by_key = {}
  local live_blocks = nil
  local still_running_count = 0
  for run_key, run_rec in pairs(st.active_runs or {}) do
    local fmeta = nil
    if run_rec.meta_path and util.file_exists(run_rec.meta_path) then
      local meta = util.read_json(run_rec.meta_path)
      if meta and (meta.status == "done" or meta.status == "error" or meta.status == "timeout" or meta.status == "interrupted") then
        fmeta = meta
      end
    elseif run_rec.block_id and (tick_now - (run_rec.started_epoch or 0)) >= 2 then
      if live_blocks == nil then
        live_blocks = {}
        local bl = rexc.list_blocks(st.session_id) or {}
        for _, b in ipairs(bl) do
          if b.block_id then live_blocks[b.block_id] = true end
        end
      end
      if not live_blocks[run_rec.block_id] then
        fmeta = { status = "interrupted", exit_code = 130, interrupted = true }
      end
    end
    if fmeta then
      finished[#finished + 1] = { key = run_key, meta = fmeta }
      finished_by_key[run_key] = fmeta
    else
      still_running_count = still_running_count + 1
    end
  end

  -- Accumulate active execution time ONLY for the union of actually-active intervals in [win_start, tick_now].
  -- Finished runs are truncated at meta.ended_at so delayed ticks or sleep never count idle time.
  local active_before = count_active_runs(st)
  local busy_added = 0
  if active_before > 0 then
    local win_start = ctx._last_busy_epoch
    if win_start and tick_now > win_start then
      local intervals = active_run_intervals(st, win_start, tick_now, finished_by_key)
      busy_added = interval_union_seconds(intervals)
      if busy_added > 0 then
        st.busy_seconds = (tonumber(st.busy_seconds) or 0) + busy_added
      end
    end
    if still_running_count > 0 then
      ctx._last_busy_epoch = tick_now
    else
      ctx._last_busy_epoch = nil
    end
  else
    ctx._last_busy_epoch = nil
  end

  for _, f in ipairs(finished) do
    handle_run_finished(ctx, f.key, f.meta)
    if ctx._abort_reconcile_save or st.stage == "aborted" or st.stage == "done" then
      return
    end
  end

  -- 1b. Check if any interactive Escalate TUI pane exited -> automatically resume deterministic tests & review!
  local has_active_escalate = false
  for _, tid in ipairs(st.task_order or {}) do
    local t = st.tasks and st.tasks[tid]
    if t and t.escalated_block_id and t.escalated_block_id ~= "" then
      local esc_done = false
      if t.escalated_meta_path and util.file_exists(t.escalated_meta_path) then
        local em = util.read_json(t.escalated_meta_path)
        if em and (em.status == "done" or em.status == "error" or em.status == "interrupted") then
          esc_done = true
        end
      elseif not rexc.block_exists(t.escalated_block_id, st.session_id) then
        esc_done = true
      end
      if esc_done then
        local old_esc_bid = t.escalated_block_id
        t.escalated_block_id = nil
        t.escalated_meta_path = nil
        t.budget_blocked_run = nil
        if old_esc_bid and rexc.block_exists(old_esc_bid, st.session_id) then
          pcall(rexc.close_block, st.session_id, old_esc_bid)
        end
        t.error_signatures = {}
        t.status = "verifying"
        state.clear_waiting(st, tid)
        state.record_event(st, "escalate_done", "interactive escalation exited; re-running verification for " .. tid)
        state.save(rdir, st)
        handle_code_done(ctx, {
          task_id = tid,
          round = math.max(1, tonumber(t.round) or 1),
          role = t.code_role or "code_complex",
          _refresh_brief = true,
        })
      else
        has_active_escalate = true
      end
    end
  end

  -- 1b_net. Drain due stepped-backoff network retries without blocking reconcile_once.
  local pending_retry_tids = {}
  local has_pending_backoff = false
  if type(st.pending_retries) == "table" then
    local rkeys = {}
    for k in pairs(st.pending_retries) do rkeys[#rkeys + 1] = k end
    table.sort(rkeys)
    local cur_now = now_epoch(ctx)
    for _, rkey in ipairs(rkeys) do
      local entry = st.pending_retries[rkey]
      local tid = type(entry) == "table" and entry.task_id or nil
      local t = tid and st.tasks and st.tasks[tid] or nil
      if type(entry) ~= "table"
        or (tid and (not t or t.status == "done" or t.status == "skipped" or t.waiting_human or (t.escalated_block_id and t.escalated_block_id ~= "") or has_active_run_for_task(st, tid)))
        or (not tid and (st.waiting_human or has_active_run_for_task(st, nil)))
      then
        st.pending_retries[rkey] = nil
        state.save(rdir, st)
      elseif t and (entry.phase == "review" or entry.phase == "triage" or entry.phase == "review_arbiter") and is_stale_contract(t, entry.contract_version) then
        st.pending_retries[rkey] = nil
        trigger_or_park_reverify(
          ctx,
          tid,
          string.format("re-verifying %s instead of firing stale backoff %s after plan update", tid, tostring(entry.phase))
        )
      elseif st.conductor_paused and handoff.is_conductor_subrole(entry.role) then
        st.pending_retries[rkey] = nil
        if t then
          t.status = "awaiting_conductor"
          t.awaiting_step = entry.phase or entry.role
          t.awaiting_round = entry.round or 1
          t.awaiting_prompt = entry.prompt
          t.awaiting_contract_version = entry.contract_version or (tonumber(t.contract_version) or 1)
        elseif entry.phase == "summary" then
          st.stage = "working"
        end
        state.save(rdir, st)
      elseif st.freeze_dispatch then
        has_pending_backoff = true
        if tid then pending_retry_tids[tid] = true end
      elseif cur_now >= (tonumber(entry.retry_at) or 0) then
        st.pending_retries[rkey] = nil
        local dispatch_opts = {
          task_id = tid,
          role = entry.role,
          phase = entry.phase,
          round = entry.round,
          attempt = entry.attempt or 1,
          net_retry = entry.net_retry or 1,
          cwd = entry.cwd,
          access = entry.access,
          prompt = entry.prompt,
          extra_add_dirs = entry.extra_add_dirs,
          contract_version = entry.contract_version,
        }
        if entry.phase == "code" and t then
          local rv_round = math.max(1, tonumber(entry.round or t.round) or 1)
          local wt_cwd = (type(t.worktree_dir) == "string" and t.worktree_dir ~= "") and t.worktree_dir or entry.cwd
          local brief_path, result_path = refresh_task_brief(rdir, st, t, rv_round)
          local code_role = ((t.complexity == "complex") and "code_complex" or "code_simple")
          t.code_role = code_role
          dispatch_opts.role = code_role
          dispatch_opts.round = rv_round
          dispatch_opts.cwd = wt_cwd
          dispatch_opts.contract_version = tonumber(t.contract_version) or 1
          dispatch_opts.prompt = string.format(
            "Read task brief `%s` and spec `%s`, implement the task in worktree `%s`, run tests for all test points, and write your summary to `%s`. Do NOT git commit or push.",
            brief_path, tostring(st.spec_path or ""), tostring(wt_cwd or ""), result_path
          )
        elseif entry.phase == "summary" then
          dispatch_opts.prompt = build_summary_prompt(cfg, rdir, st)
        end
        state.save(rdir, st)
        spawn_wrapped_run(ctx, dispatch_opts)
      else
        has_pending_backoff = true
        if tid then pending_retry_tids[tid] = true end
      end
    end
  end

  -- 1c. Crash / orphan intermediate-state self-recovery:
  --     If wf_daemon restarted mid-pytest or mid-step, recover any task stuck in an intermediate
  --     status with NO live entry in st.active_runs so it NEVER hangs silently!
  local active_tids = {}
  for _, rec in pairs(st.active_runs or {}) do
    if rec and rec.task_id then active_tids[rec.task_id] = true end
  end
  for _, tid in ipairs(st.task_order or {}) do
    local t = st.tasks and st.tasks[tid]
    if t and not active_tids[tid] and not pending_retry_tids[tid] and not (t.escalated_block_id and t.escalated_block_id ~= "") and not t.waiting_human and not t.budget_blocked_run and not t.needs_reverify then
      if t.status == "verifying" or t.status == "merging" or t.status == "reviewing" or t.status == "triaging" or t.status == "arbitrating" then
        if not can_resume_task_now(st, cfg, t) then
          t.status = "waiting"
          t.needs_reverify = true
          t.reviewed_tree = nil
          t.verified_contract_version = nil
          state.record_event(st, "orphan_deferred", string.format("deferred orphaned %s verification until unfrozen/dependencies ready", tid), { task_id = tid })
          state.save(rdir, st)
        else
          local rnd = math.max(1, tonumber(t.round) or 1)
          local rev_path = util.join_path(state.task_dir(rdir, tid), string.format("review-%d.json", rnd))
          local has_valid_rev = (type(util.read_json(rev_path)) == "table") and (not is_stale_contract(t, t.verified_contract_version))
          local can_resume_arbiter_direct = (t.status == "arbitrating") and has_valid_rev
          local can_resume_triage_direct = (t.status == "triaging") and has_valid_rev
          if can_resume_arbiter_direct then
            local aprompt = build_review_arbiter_prompt(rdir, st, t, tid, rnd)
            local acv = tonumber(t.verified_contract_version or t.contract_version) or 1
            t.status = "arbitrating"
            state.record_event(st, "arbiter_resumed", string.format("resuming review_arbiter in-place for %s (round %d)", tid, rnd), { task_id = tid })
            state.save(rdir, st)
            spawn_wrapped_run(ctx, {
              task_id = tid,
              role = "review_arbiter",
              phase = "review_arbiter",
              round = rnd,
              cwd = t.worktree_dir,
              access = "read-only",
              prompt = aprompt,
              contract_version = acv,
            })
          elseif can_resume_triage_direct then
            local tprompt, rpath = build_triage_prompt(rdir, st, t, tid, rnd)
            local tcv = tonumber(t.verified_contract_version or t.contract_version) or 1
            if st.conductor_paused then
              t.status = "awaiting_conductor"
              t.awaiting_step = "triage"
              t.awaiting_round = rnd
              t.awaiting_review_path = rpath
              t.awaiting_prompt = tprompt
              t.awaiting_contract_version = tcv
              state.save(rdir, st)
            else
              t.status = "triaging"
              state.record_event(st, "triage_resumed", string.format("resuming triage in-place for %s (round %d)", tid, rnd), { task_id = tid })
              state.save(rdir, st)
              spawn_wrapped_run(ctx, {
                task_id = tid,
                role = "triage",
                phase = "triage",
                round = rnd,
                cwd = t.worktree_dir,
                access = "read-only",
                prompt = tprompt,
                contract_version = tcv,
              })
            end
          else
            t.status = "verifying"
            state.record_event(st, "orphan_recovered", string.format("resuming verification for orphaned %s (status=%s)", tid, tostring(t.status)))
            state.save(rdir, st)
            handle_code_done(ctx, {
              task_id = tid,
              round = rnd,
              role = t.code_role or "code_complex",
              _refresh_brief = true,
            })
          end
        end
      elseif t.status == "working" or t.status == "dispatched" or t.status == "conflict" then
        t.round = math.max(0, (tonumber(t.round) or 1) - 1)
        t.status = "pending"
        state.record_event(st, "orphan_recovered", string.format("re-queued orphaned %s (status was %s)", tid, tostring(t.status)))
        state.save(rdir, st)
      end
    end
  end

  -- Reconcile any persisted pending_push_sha reservation (landed recovery or stale owner cleanup)
  -- without ever executing git push again if already landed.
  if reconcile_pending_push(ctx) then
    return
  end
  if ctx._abort_reconcile_save or st.stage == "aborted" or st.stage == "done" then
    return
  end

  -- Recover orphaned `summary` stage if daemon restarted before summary finished,
  -- recover legacy `waiting_kind="acceptance"` runs lacking an acceptance baseline SHA,
  -- OR finalize delivery immediately when summary already succeeded or `summary_failed` was accepted.
  if st.stage == "summary" and count_active_runs(st) == 0 and not has_pending_backoff and not st.conductor_paused and not st.freeze_dispatch and not st.pushed_back and not st.budget_blocked_run then
    local has_acc_baseline = delivery.validate_acceptance_baseline_sha(st)
    if not has_acc_baseline and (not st.waiting_human or st.waiting_kind == "acceptance") then
      -- Legacy summary-stage state (including old waiting_kind="acceptance" parked for manual push-back)
      -- lacking a valid acceptance baseline: clear stale acceptance wait and fall back to working
      -- so baseline SHA (and test_cmd / not_configured result) is established before delivery.
      if st.waiting_human and st.waiting_kind == "acceptance" then
        state.clear_waiting(st)
        st.last_conductor_notify_key = nil
        st.conductor_notify_state = nil
        st.last_fallback_alert_key = nil
        state.record_event(st, "legacy_acceptance_recovery", "cleared stale legacy acceptance wait lacking baseline SHA to re-run acceptance")
      end
      st.stage = "working"
      if not save_existing_state(ctx) then return end
    elseif not st.waiting_human then
      if delivery.has_valid_summary(st) or delivery.is_summary_failed_accepted(st) then
        finalize_delivery(ctx)
        if ctx._abort_reconcile_save or st.stage == "aborted" or st.stage == "done" then
          return
        end
      else
        st.stage = "working"
        if not save_existing_state(ctx) then return end
      end
    end
  end

  -- 1d. Resume any run-level or task-level step previously blocked by budget after extend_budget,
  -- or re-verify tasks whose verification/review contract changed via CR while paused.
  -- Keep budget_blocked_run intact on disk until spawn_wrapped_run succeeds and registers active_runs!
  if st.stage == "dispatch" or st.stage == "working" or st.stage == "summary" then
    if st.budget_blocked_run and not st.waiting_human and not st.freeze_dispatch and not has_active_run_for_task(st, nil) then
      local resume_opts = util.deepcopy(st.budget_blocked_run)
      local bphase = resume_opts.phase or resume_opts.role
      if bphase == "summary" then
        local stats = dag.completion_stats(st)
        local base_ok = delivery.validate_acceptance_baseline_sha(st)
        local post_ok = base_ok and delivery.check_post_acceptance_changes(st)
        local acc_ok = base_ok and (delivery.is_acceptance_passed(st.acceptance) or delivery.is_acceptance_accepted(st))
        if not dag.all_done(st) or stats.done == 0 then
          st.budget_blocked_run = nil
          if st.stage == "summary" then st.stage = "working" end
          state.save(rdir, st)
        elseif stats.skipped > 0 and not delivery.is_partial_delivery_accepted(st, stats) then
          st.budget_blocked_run = nil
          st.stage = "working"
          state.save(rdir, st)
        elseif not base_ok or not post_ok or not acc_ok then
          st.budget_blocked_run = nil
          st.stage = "working"
          state.save(rdir, st)
        elseif count_active_runs(st) == 0 and not st.conductor_paused then
          resume_opts.prompt = build_summary_prompt(cfg, rdir, st)
          resume_opts._resuming_budget_blocked = true
          spawn_wrapped_run(ctx, resume_opts)
        end
      elseif not (st.conductor_paused and handoff.is_conductor_subrole(resume_opts.role)) then
        resume_opts._resuming_budget_blocked = true
        spawn_wrapped_run(ctx, resume_opts)
      end
    end
    for _, tid in ipairs(st.task_order or {}) do
      local t = st.tasks[tid]
      if t
        and t.needs_reverify == true
        and t.status == "waiting"
        and not t.waiting_human
        and not (t.escalated_block_id and t.escalated_block_id ~= "")
        and not has_active_run_for_task(st, tid)
      then
        if can_resume_task_now(st, cfg, t) then
          local rv_round = math.max(1, tonumber(t.round) or 1)
          trigger_or_park_reverify(
            ctx,
            tid,
            string.format("re-verifying %s after mid-run plan update (round %d)", tid, rv_round)
          )
        end
      elseif t
        and t.budget_blocked_run
        and t.status == "waiting"
        and not t.waiting_human
        and not (t.escalated_block_id and t.escalated_block_id ~= "")
        and not has_active_run_for_task(st, tid)
      then
        local resume_opts = util.deepcopy(t.budget_blocked_run)
        local bphase = resume_opts.phase or resume_opts.role
        local blocked_by_conductor = st.conductor_paused and handoff.is_conductor_subrole(resume_opts.role)
        if not blocked_by_conductor and can_resume_task_now(st, cfg, t) then
          if bphase == "code" then
            -- Refresh task.md, prompt, and role from latest task definition & spec_path
            -- while preserving original round, worktree, and prior rework/resume context.
            local rv_round = math.max(1, tonumber(resume_opts.round or t.round) or 1)
            local wt_cwd = (type(t.worktree_dir) == "string" and t.worktree_dir ~= "") and t.worktree_dir or resume_opts.cwd
            local brief_path, result_path = refresh_task_brief(rdir, st, t, rv_round)
            local code_role = ((t.complexity == "complex") and "code_complex" or "code_simple")
            t.code_role = code_role
            resume_opts.role = code_role
            resume_opts.phase = "code"
            resume_opts.round = rv_round
            resume_opts.cwd = wt_cwd
            resume_opts.contract_version = tonumber(t.contract_version) or 1
            resume_opts.prompt = string.format(
              "Read task brief `%s` and spec `%s`, implement the task in worktree `%s`, run tests for all test points, and write your summary to `%s`. Do NOT git commit or push.",
              brief_path, tostring(st.spec_path or ""), tostring(wt_cwd or ""), result_path
            )
            resume_opts._resuming_budget_blocked = true
            spawn_wrapped_run(ctx, resume_opts)
          elseif (bphase == "review" or bphase == "triage" or bphase == "review_arbiter") and is_stale_contract(t, resume_opts.contract_version) then
            trigger_or_park_reverify(
              ctx,
              tid,
              string.format("re-verifying %s instead of resuming stale %s after plan update", tid, tostring(bphase))
            )
          else
            resume_opts._resuming_budget_blocked = true
            spawn_wrapped_run(ctx, resume_opts)
          end
        end
      end
    end
  end

  -- 2. Drain parked awaiting_conductor tasks once conductor has recovered, then dispatch ready DAG tasks
  if st.stage == "dispatch" or st.stage == "working" then
    if not st.conductor_paused and not st.freeze_dispatch then
      for _, tid in ipairs(st.task_order or {}) do
        local t = st.tasks[tid]
        if t and t.status == "awaiting_conductor" then
          if is_stale_contract(t, t.awaiting_contract_version) then
            trigger_or_park_reverify(
              ctx,
              tid,
              string.format("re-verifying %s instead of resuming stale awaiting_conductor step", tid)
            )
          elseif can_resume_task_now(st, cfg, t) then
            local step = t.awaiting_step or "triage"
            local rnd = t.awaiting_round or t.round or 1
            local prompt = t.awaiting_prompt
            local acv = t.awaiting_contract_version or (tonumber(t.contract_version) or 1)
            t.awaiting_step = nil
            t.awaiting_prompt = nil
            t.awaiting_contract_version = nil
            if step == "review" then
              t.status = "reviewing"
              state.save(rdir, st)
              spawn_wrapped_run(ctx, {
                task_id = tid,
                role = "review",
                phase = "review",
                round = rnd,
                cwd = t.worktree_dir,
                access = "read-only",
                prompt = prompt,
                contract_version = acv,
              })
            else
              t.status = "triaging"
              state.save(rdir, st)
              spawn_wrapped_run(ctx, {
                task_id = tid,
                role = "triage",
                phase = "triage",
                round = rnd,
                cwd = t.worktree_dir,
                access = "read-only",
                prompt = prompt,
                contract_version = acv,
              })
            end
          end
        end
      end
    end

    -- Allow prerequisite tasks of dep-blocked resume tasks to obtain scheduling slots
    -- without being deadlocked by the parked resume task's waiting status, owns, or lockfile flag.
    local sched_tasks = {}
    local has_dep_blocked = false
    for tid, t in pairs(st.tasks or {}) do
      if is_dep_blocked_resume_task(st, t) then
        has_dep_blocked = true
        local copy = util.deepcopy(t)
        copy.status = "pending"
        sched_tasks[tid] = copy
      else
        sched_tasks[tid] = t
      end
    end
    local sched_st = has_dep_blocked and {
      freeze_dispatch = st.freeze_dispatch,
      task_order = st.task_order,
      tasks = sched_tasks,
    } or st
    local ready = dag.ready_tasks(sched_st, cfg)
    for _, tid in ipairs(ready) do
      st.stage = "working"
      dispatch_code(ctx, tid, nil, nil)
    end

    -- 3. Check all tasks complete -> enforce delivery gates -> full acceptance test -> summary
    if not st.conductor_paused and not st.freeze_dispatch and not st.waiting_human and not has_pending_backoff and dag.all_done(st) and count_active_runs(st) == 0 and st.stage ~= "summary" and st.stage ~= "done" then
      local stats = dag.completion_stats(st)
      if stats.done == 0 then
        local msg = string.format("没有任何任务完成（已完成 0/%d，跳过 %d），不能生成汇总或推回", stats.total, stats.skipped)
        state.set_waiting(st, "nothing_delivered", msg, { "retry", "abort" }, nil)
        handoff.append_live_feed(rdir, "nothing_delivered", msg)
        save_existing_state(ctx)
      elseif stats.skipped > 0 and not delivery.is_partial_delivery_accepted(st, stats) then
        local msg = string.format(
          "存在被跳过的任务（已完成 %d/%d，跳过 %d: %s），需确认接受部分交付 (action=accept) 或重跑跳过任务 (action=retry) 后才能继续验收与推回",
          stats.done, stats.total, stats.skipped, table.concat(stats.skipped_ids, ", ")
        )
        state.set_waiting(st, "partial_delivery", msg, { "retry", "accept", "abort" }, nil)
        handoff.append_live_feed(rdir, "partial_delivery", msg)
        save_existing_state(ctx)
      else
        local acc = type(st.acceptance) == "table" and st.acceptance or nil
        local has_valid_baseline = delivery.validate_acceptance_baseline_sha(st)
        local acceptance_ready = false

        if has_valid_baseline then
          -- Existing valid acceptance baseline: NEVER silently overwrite it on post-acceptance non-docs commits!
          -- Halt at delivery_blocked and require explicit user `retry` to establish a new baseline.
          local acc_post_ok, acc_post_err = delivery.check_post_acceptance_changes(st)
          if not acc_post_ok then
            local msg = "不满足交付条件: " .. tostring(acc_post_err or "验收之后需求分支存在 docs_dir 以外的改动")
            state.set_waiting(st, "delivery_blocked", msg, { "retry", "abort" }, nil)
            handoff.append_live_feed(rdir, "delivery_blocked", msg)
            save_existing_state(ctx)
          else
            local pass_ok, pass_err = delivery.is_acceptance_passed(acc)
            if pass_ok or delivery.is_acceptance_accepted(st) then
              acceptance_ready = true
            else
              local msg
              local wopts = { "retry", "accept", "abort" }
              if acc.status == "branch_error" then
                msg = "验收前工作树分支/工作区校验失败: " .. tostring(acc.error or "branch error")
                wopts = { "retry", "abort" }
              elseif acc.status == "config_error" then
                msg = "项目配置 project.toml 解析失败: " .. tostring(acc.error or "parse error")
              elseif acc.timed_out or acc.status == "timeout" then
                msg = string.format("全量验收测试超时 (cmd=%s, log=%s)", tostring(acc.cmd or "-"), tostring(acc.log_path or "-"))
              elseif acc.ok == false or acc.status == "failed" then
                msg = string.format("全量验收测试失败 (exit=%s, cmd=%s, log=%s)", tostring(acc.exit_code or "-"), tostring(acc.cmd or "-"), tostring(acc.log_path or "-"))
              else
                msg = "验收记录不完整或状态矛盾: " .. tostring(pass_err)
              end
              state.set_waiting(st, "acceptance_failed", msg, wopts, nil)
              handoff.append_live_feed(rdir, "acceptance_failed", msg)
              save_existing_state(ctx)
            end
          end
        else
          -- Verify clone checked-out branch, HEAD, and working-tree cleanliness (no uncommitted changes outside docs_dir)
          -- before running acceptance so test_cmd strictly validates the committed demand branch SHA.
          local chk, chk_err = git.check_checked_out_branch(st.clone_dir, st.branch)
          local dirty_files, dirty_err = nil, nil
          local dirty_outside = {}
          if chk then
            dirty_files, dirty_err = git.list_dirty_paths(st.clone_dir)
            if dirty_files then
              local docs_dir = st.docs_dir or ("docs/" .. tostring(st.work or ""))
              for _, f in ipairs(dirty_files) do
                if not delivery.is_path_in_docs_dir(f, docs_dir) then
                  dirty_outside[#dirty_outside + 1] = f
                end
              end
            end
          end
          if not chk or not dirty_files or #dirty_outside > 0 then
            local err_msg
            if not chk then
              err_msg = "验收前工作树分支校验失败: " .. tostring(chk_err)
            elseif not dirty_files then
              err_msg = "验收前工作树状态校验失败: " .. tostring(dirty_err)
            else
              err_msg = string.format(
                "验收前工作树存在 docs_dir (%s) 以外的未提交改动，无法确认待验收代码与目标提交一致: %s",
                tostring(st.docs_dir or ("docs/" .. tostring(st.work or ""))),
                table.concat(dirty_outside, ", ")
              )
            end
            st.acceptance = {
              status = "branch_error",
              ok = false,
              configured = false,
              cmd = nil,
              exit_code = nil,
              timed_out = false,
              branch_sha = nil,
              log_path = nil,
              error = err_msg,
              at = util.now_iso(),
            }
            state.set_waiting(st, "acceptance_failed", err_msg, { "retry", "abort" }, nil)
            handoff.append_live_feed(rdir, "acceptance_failed", err_msg)
            save_existing_state(ctx)
          else
            local cur_sha = chk.branch_sha
            -- Run (or re-run) full acceptance check now
            local pcfg, pcfg_err, pcfg_path = config.load_project_config(cfg, st.project)
            if not pcfg or (pcfg.test_cmd ~= nil and type(pcfg.test_cmd) ~= "string") then
              local err_msg = (not pcfg)
                and ("项目配置 project.toml 解析失败: " .. tostring(pcfg_err or "invalid TOML"))
                or ("项目配置 project.toml 中 test_cmd 类型无效: " .. type(pcfg.test_cmd))
              st.acceptance = {
                status = "config_error",
                ok = false,
                configured = false,
                cmd = nil,
                exit_code = nil,
                timed_out = false,
                branch_sha = cur_sha,
                log_path = nil,
                config_path = pcfg_path,
                error = err_msg,
                at = util.now_iso(),
              }
              state.set_waiting(st, "acceptance_failed", err_msg, { "retry", "accept", "abort" }, nil)
              handoff.append_live_feed(rdir, "acceptance_failed", err_msg)
              save_existing_state(ctx)
            elseif pcfg.test_cmd == nil or util.trim(pcfg.test_cmd) == "" then
              st.acceptance = {
                status = "not_configured",
                ok = true,
                configured = false,
                cmd = nil,
                exit_code = nil,
                timed_out = false,
                branch_sha = cur_sha,
                log_path = nil,
                at = util.now_iso(),
              }
              add_unique_warning(st, "未配置全量测试 (project.toml 未设置 test_cmd)，跳过全量验收测试")
              state.record_event(st, "acceptance_not_configured", "未配置全量测试 (project.toml 未设置 test_cmd)", { branch_sha = cur_sha })
              if save_existing_state(ctx) then
                acceptance_ready = true
              end
            else
              local acc_log = util.join_path(rdir, "acceptance-test.log")
              local tr, terr = run_shell_check_timed(ctx, st.clone_dir, pcfg.test_cmd, acc_log, 900)
              if not tr then
                tr = {
                  ok = false,
                  exit_code = -1,
                  timed_out = false,
                  output = tostring(terr or "failed to execute acceptance test"),
                  log_path = acc_log,
                }
              end
              st.acceptance = {
                status = tr.ok and "passed" or (tr.timed_out and "timeout" or "failed"),
                ok = (tr.ok == true),
                configured = true,
                cmd = pcfg.test_cmd,
                exit_code = tr.exit_code,
                timed_out = (tr.timed_out == true),
                branch_sha = cur_sha,
                log_path = tr.log_path or acc_log,
                at = util.now_iso(),
              }
              if not tr.ok then
                local msg = tr.timed_out
                  and string.format("全量验收测试超时 (cmd=%s, log=%s)", tostring(pcfg.test_cmd), tostring(st.acceptance.log_path))
                  or string.format("全量验收测试失败 (exit=%s, cmd=%s, log=%s)", tostring(tr.exit_code), tostring(pcfg.test_cmd), tostring(st.acceptance.log_path))
                state.set_waiting(st, "acceptance_failed", msg, { "retry", "accept", "abort" }, nil)
                handoff.append_live_feed(rdir, "acceptance_failed", msg)
                save_existing_state(ctx)
              else
                state.record_event(st, "acceptance_passed", "full acceptance test passed: " .. tostring(pcfg.test_cmd), {
                  branch_sha = cur_sha,
                  log_path = st.acceptance.log_path,
                })
                handoff.append_live_feed(rdir, "acceptance_passed", "full acceptance test passed")
                if save_existing_state(ctx) then
                  acceptance_ready = true
                end
              end
            end
          end
        end

        -- Refresh control-plane state after synchronous acceptance test before launching summary
        if acceptance_ready and not ctx._abort_reconcile_save then
          if not reload_disk_state_or_abort(ctx, "post-acceptance ") then
            return
          end
          if st.stage ~= "aborted" and not st.freeze_dispatch and not st.conductor_paused and not st.waiting_human and dag.all_done(st) then
            st.stage = "summary"
            st.summary_path = nil
            if save_existing_state(ctx, {
              before_write = function(merged_st, disk_cur)
                if disk_cur.stage == "aborted" or disk_cur.stage == "done" or disk_cur.pushed_back == true then
                  return false, "control state changed to " .. tostring(disk_cur.stage)
                end
                return true, nil, merged_st
              end,
            }) then
              spawn_wrapped_run(ctx, {
                role = "summary",
                phase = "summary",
                round = 1,
                cwd = st.clone_dir,
                access = "read-only",
                prompt = build_summary_prompt(cfg, rdir, st),
              })
            end
          end
        end
      end
    end
  end

  if ctx._abort_reconcile_save or st.stage == "aborted" then
    return
  end

  -- 3b. ZERO-SILENT-STOP WATCHDOG:
  --     If NOTHING is running (`active_runs == 0` & no Escalate pane & no live push in progress) and the project is NOT done/aborted,
  --     `waiting_human` MUST be true so Layer 4 proactively notifies the Conductor / User!
  local has_active_push = delivery.inspect_pending_push(cfg, st, now_epoch(ctx)).active
  if count_active_runs(st) == 0
    and not has_active_escalate
    and not has_active_push
    and not has_pending_backoff
    and not st.waiting_human
    and st.stage ~= "done"
    and st.stage ~= "aborted"
    and #(st.task_order or {}) > 0
  then
    if st.conductor_paused then
      state.set_waiting(st, "conductor_quota", st.freeze_reason or "指挥模型额度暂停，等待额度恢复", { "resume_conductor", "abort" }, nil)
      state.save(rdir, st)
    elseif st.freeze_dispatch then
      state.set_waiting(st, "spec_change", st.freeze_reason or "派发处于冻结状态，等待确认解冻", { "unfreeze", "abort" }, nil)
      state.save(rdir, st)
    else
      -- Detect pending tasks blocked by a skipped dependency (or any other DAG deadlock)
      local blocked_tid, skipped_dep = nil, nil
      local first_unfinished = nil
      for _, tid in ipairs(st.task_order or {}) do
        local t = st.tasks and st.tasks[tid]
        if t and t.status ~= "done" and t.status ~= "skipped" then
          first_unfinished = first_unfinished or tid
          if t.status == "pending" or is_dep_blocked_resume_task(st, t) then
            for _, dep in ipairs(t.depends_on or {}) do
              local dt = st.tasks and st.tasks[dep]
              if dt and dt.status == "skipped" then
                blocked_tid = tid
                skipped_dep = dep
                break
              end
            end
          end
          if blocked_tid then break end
        end
      end
      if blocked_tid then
        local msg = string.format("下游任务 %s 因前置依赖 %s 已被跳过而无法继续派发，请决定是一并跳过 %s 还是调整计划", blocked_tid, tostring(skipped_dep), blocked_tid)
        if st.tasks[blocked_tid] then st.tasks[blocked_tid].status = "waiting" end
        state.set_waiting(st, "blocked_dependency", msg, { "skip", "abort" }, blocked_tid)
      else
        state.set_waiting(st, "stalled", "当前无在跑子任务且项目尚未完成，请指挥核查状态并决定重试或终止", { "retry", "abort" }, first_unfinished)
      end
      state.save(rdir, st)
    end
  end

  -- Update active-time watermark and persist accumulated busy_seconds
  if count_active_runs(st) > 0 then
    if ctx._last_busy_epoch == nil then
      ctx._last_busy_epoch = now_epoch(ctx)
    end
  else
    ctx._last_busy_epoch = nil
  end
  if busy_added > 0 then
    state.save(rdir, st)
  end

  -- 4. Deliver any pending gate OR final completion report to the interactive Discuss Conductor
  --    (or pop direct cross-device Rex alert if Conductor itself is paused on quota / closed)!
  if st.pending_completion_notify then
    pcall(handoff.notify_conductor_completion, cfg, rdir, st)
  elseif st.waiting_human then
    pcall(handoff.notify_conductor_if_needed, cfg, rdir, st)
  end
end

-- Handle an OSC 7501 `terminal.program_status_changed` event for active runs:
-- records when a run enters/exits human-input `blocked` wait so blocked time is excluded from busy_seconds.
-- Returns true if the caller should run a reconcile tick.
function M.handle_program_status_changed(ctx, ev)
  if type(ctx) ~= "table" or not ctx.st or type(ev) ~= "table" or type(ev.record) ~= "table" then
    return false
  end
  local st, rdir = ctx.st, ctx.rdir
  local rec_state = ev.record.state
  local bid = ev.block_id
  local ts = now_epoch(ctx)

  if rec_state == "blocked" then
    if bid and bid ~= "" then
      for _, run_rec in pairs(st.active_runs or {}) do
        if run_rec and run_rec.block_id == bid then
          if run_rec.blocked_since == nil then
            run_rec.blocked_since = ts
          end
        end
      end
    end
    state.set_waiting(st, "blocked", (ev.record.msg or "terminal reported blocked"), { "escalate", "abort" }, nil)
    if bid and bid ~= "" then
      pcall(rexc.reveal_block, st.session_id, bid)
    end
    if rdir then state.save(rdir, st) end
    return true
  end

  local unblocked_any = false
  if bid and bid ~= "" then
    for _, run_rec in pairs(st.active_runs or {}) do
      if run_rec and run_rec.block_id == bid and run_rec.blocked_since ~= nil then
        local bs = tonumber(run_rec.blocked_since)
        run_rec.blocked_since = nil
        if bs and ts > bs then
          run_rec.blocked_intervals = run_rec.blocked_intervals or {}
          run_rec.blocked_intervals[#run_rec.blocked_intervals + 1] = { bs, ts }
        end
        unblocked_any = true
      end
    end
  end

  if unblocked_any then
    local any_still_blocked = false
    for _, run_rec in pairs(st.active_runs or {}) do
      if run_rec and run_rec.blocked_since ~= nil then
        any_still_blocked = true
        break
      end
    end
    if not any_still_blocked and st.waiting_human and st.waiting_kind == "blocked" then
      state.clear_waiting(st)
    end
    if rdir then state.save(rdir, st) end
    return true
  end

  if rec_state == "error" or rec_state == "done" then
    return true
  end
  return false
end

function M.run_daemon(cfg, rdir)
  local ok_dir, real_or_err = handoff.check_run_dir_in_cache_root(cfg, rdir)
  if not ok_dir then return nil, real_or_err end
  rdir = real_or_err

  local ok_lock, lerr = state.acquire_lock(rdir)
  if not ok_lock then return nil, lerr end

  local st, err = state.load(rdir)
  if not st then
    state.release_lock(rdir)
    return nil, "failed to load state: " .. tostring(err)
  end

  local ctx = { cfg = cfg, st = st, rdir = rdir }
  if st.session_id then
    pcall(rexc.ensure_attached, st.session_id)
  end

  -- Initial reconcile (crash recovery + initial dispatch)
  M.reconcile_once(ctx)

  if not rex.on or not rex.every then
    state.release_lock(rdir)
    return { ok = true, stage = st.stage }
  end

  local interval = (cfg.settings and cfg.settings.reconcile_interval_seconds) or 2
  local function tick()
    local ok, terr = xpcall(function()
      -- Reload state in case an external action (wf_override / wf_cr / wf_resolve_gate) updated it;
      -- if state.json is missing or corrupt, do NOT continue running reconcile_once on stale memory.
      local fresh, ferr = state.load(rdir)
      if not fresh then
        rex.log("error", "wf_daemon failed to load state.json: " .. tostring(ferr))
        return
      end
      ctx.st = fresh
      if ctx.st.stage == "done" or ctx.st.stage == "aborted" then
        if ctx.st.stage == "done" and ctx.st.pending_completion_notify then
          pcall(handoff.notify_conductor_completion, cfg, rdir, ctx.st)
          if ctx.st.pending_completion_notify and (now_epoch(ctx) - (tonumber(ctx.st.completed_epoch) or now_epoch(ctx))) < 25 then
            return
          end
        end
        state.release_lock(rdir)
        rex.stop(0)
        return
      end
      M.reconcile_once(ctx)
    end, debug.traceback)
    if not ok then
      rex.log("error", "wf_daemon tick error: " .. tostring(terr))
    end
  end

  rex.on("terminal.program_status_changed", function(_evctx, ev)
    if not ev or not ev.record then return end
    local rec_state = ev.record.state
    local has_blocked = (ctx.st and ctx.st.waiting_kind == "blocked")
    if not has_blocked and ctx.st then
      for _, run_rec in pairs(ctx.st.active_runs or {}) do
        if run_rec and run_rec.blocked_since ~= nil then
          has_blocked = true
          break
        end
      end
    end
    if rec_state == "blocked" or rec_state == "error" or rec_state == "done" or has_blocked then
      local fresh = state.load(rdir)
      if fresh then ctx.st = fresh end
      if M.handle_program_status_changed(ctx, ev) then
        tick()
      end
    end
  end)

  rex.on("terminal.child_exited", function(_evctx, _ev)
    rex.after(0.2, tick)
  end)

  rex.on("block_closed", function(_evctx, _ev)
    rex.after(0.2, tick)
  end)

  rex.every(interval, tick)
  rex.log("info", "wf_daemon watching " .. st.run_id .. " (stage=" .. st.stage .. ")")
end

M.budget_ok = budget_ok
M.handle_code_done = handle_code_done
M.finish_and_merge_task = finish_and_merge_task
M.handle_review_done = handle_review_done
M.handle_triage_done = handle_triage_done
M.handle_review_arbiter_done = handle_review_arbiter_done
M.handle_summary_done = handle_summary_done
M.handle_run_finished = handle_run_finished

return M
