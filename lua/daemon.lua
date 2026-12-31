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

local function allocate_worktree_slot(st, task_id)
  local t = st.tasks[task_id]
  if t.worktree_slot and t.worktree_dir then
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
    state.set_waiting(st, "quota", perr, { "fallback", "skip", "abort" }, opts.task_id)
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
    if cfg.settings and cfg.settings.auto_fallback_on_quota ~= false then
      local fb = agent.next_fallback(cfg, st, opts.role, prof.name)
      if fb then
        prof = agent.resolve_profile(cfg, st, opts.role, task, { profile_name = fb })
      end
    end
    if not prof or st.exhausted_profiles[prof.name] then
      if task then task.status = "waiting" end
      state.set_waiting(st, "quota", q.reason, { "fallback", "skip", "abort" }, opts.task_id)
      state.save(rdir, st)
      return nil, q.reason
    end
  elseif q.warning then
    st.warnings[#st.warnings + 1] = q.warning
  end

  local base_dir = opts.task_id and state.task_dir(rdir, opts.task_id) or rdir
  local meta_path = util.join_path(base_dir, string.format("meta-%s-r%d.json", opts.role, opts.round or 0))
  local log_path = util.join_path(base_dir, "logs", string.format("%s-r%d.log", opts.role, opts.round or 0))
  local out_file = util.join_path(base_dir, string.format("out-%s-r%d.txt", opts.role, opts.round or 0))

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
    if task then task.status = "waiting" end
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
    and (not cfg.settings or cfg.settings.auto_prompt_on_complete ~= false or cfg.settings.force_close_workers == true)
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
  os.remove(meta_path)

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
    if task then task.status = "waiting" end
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

  local slot = allocate_worktree_slot(st, task_id)
  local wt_dir = worktree_dir(st, slot)
  local task_branch = st.branch .. "-" .. task_id

  if (round > 1 or dispatch_opts.no_round_increment) and task.worktree_dir and util.file_exists(util.join_path(task.worktree_dir, ".git")) then
    -- Rework / conflict / quota-fallback round: KEEP existing dirty worktree and uncommitted work as-is!
    wt_dir = task.worktree_dir
    task_branch = task.task_branch or task_branch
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

local function handle_task_failure(ctx, task_id, kind, reason, sig)
  local cfg, st, rdir = ctx.cfg, ctx.st, ctx.rdir
  local task = st.tasks[task_id]
  -- max_rounds is the total number of coding rounds per task (e.g. 3 = 1 initial + up to 2 reworks).
  local max_rounds = (cfg.settings and cfg.settings.max_rounds) or 3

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

  local review_prompt = string.format(
    "Review task %s (%s) round %d.\nSpec: `%s`\nTask brief: `%s`\nDiff patch: `%s`\nTest output: `%s`\nTest points: %s\nScope drift outside owns: %s\nOutput strict JSON matching review schema.",
    task_id,
    task.title or "",
    round,
    tostring(st.spec_path or ""),
    util.join_path(tdir, "task.md"),
    diff_path,
    test_log,
    rex.json.encode(task.test_points or {}),
    rex.json.encode(task.scope_drift or {})
  )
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
  local rev_prof = agent.resolve_profile(cfg, st, "review", task)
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
    contract_version = start_cv,
  })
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
    if task then task.status = "waiting" end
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
    if task then task.status = "waiting" end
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
    if task then task.status = "waiting" end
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

local function handle_summary_done(ctx, parsed_out)
  local cfg, st, rdir = ctx.cfg, ctx.st, ctx.rdir
  local summary_rel = util.join_path(st.docs_dir or ("docs/" .. st.work), "03-summary.md")
  local summary_abs = util.join_path(st.clone_dir, summary_rel)
  local archive_summary = util.join_path(rdir, "03-summary.md")
  if parsed_out.text and util.trim(parsed_out.text) ~= "" then
    local clean_summary = util.strip_trailing_whitespace(parsed_out.text)
    if clean_summary ~= "" and not util.ends_with(clean_summary, "\n") then
      clean_summary = clean_summary .. "\n"
    end
    util.atomic_write(summary_abs, clean_summary)
    util.atomic_write(archive_summary, clean_summary)
    git.commit_files_in_clone(st.clone_dir, { summary_rel }, "docs: add workflow acceptance summary")
  end

  local want_auto_push = cfg.settings
    and cfg.settings.auto_push_back_on_complete == true
    and (cfg.settings.auto_prompt_on_complete ~= false or cfg.settings.force_auto_push_back == true)

  if want_auto_push and st.is_git ~= false and st.cloned and st.clone_dir then
    local pb_ok, pb_err = git.push_back_to_origin(st.clone_dir, st.branch)
    if pb_ok then
      st.summary_path = util.file_exists(archive_summary) and archive_summary or summary_abs
      st.pushed_back = true
      st.completed_epoch = now_epoch(ctx)
      st.stage = "done"
      state.clear_waiting(st)
      state.record_event(st, "pushed_back", "auto-pushed branch " .. st.branch .. " to origin repo " .. tostring(st.origin_repo))
      handoff.append_live_feed(rdir, "done", "all tasks completed & branch " .. tostring(st.branch) .. " pushed to local origin repo")
      if st.session_id and st.discuss_block_id and cfg.settings.notify_conductor_on_gate ~= false and cfg.settings.auto_prompt_on_complete ~= false then
        st.pending_completion_notify = true
      end
      state.save(rdir, st)
      if st.pending_completion_notify then
        pcall(handoff.notify_conductor_completion, cfg, rdir, st)
      end
      return
    else
      st.warnings[#st.warnings + 1] = "auto push-back failed: " .. tostring(pb_err)
    end
  end

  st.summary_path = summary_abs
  st.stage = "summary"
  state.set_waiting(st, "acceptance", "All tasks completed; review " .. summary_rel .. " and approve push-back/merge", { "abort" }, nil)
  state.save(rdir, st)

  -- Only pop modal UI picker if interactive Discuss Conductor is unavailable;
  -- when Discuss is alive, `notify_conductor_if_needed` routes acceptance cleanly through the Conductor!
  local discuss_alive = st.session_id and st.discuss_block_id and rexc.block_exists(st.discuss_block_id, st.session_id)
  if not discuss_alive and cfg.settings and cfg.settings.auto_prompt_on_complete ~= false then
    local rex_bin = (os.getenv("HOME") or "") .. "/.local/bin/rex"
    if not util.file_exists(rex_bin) then rex_bin = "rex" end
    pcall(function()
      rex.exec.start({ rex_bin, "do", "wf_acceptance_prompt", "run_dir=" .. rdir }, { detach = true })
    end)
  end
end

local function handle_run_finished(ctx, run_key, meta)
  local cfg, st, rdir = ctx.cfg, ctx.st, ctx.rdir
  -- Sync latest control-plane state so preemption markers and conductor overrides are visible
  local disk_st = state.load(rdir)
  if disk_st then
    state.merge_control_updates(disk_st, st)
  end

  local run_rec = st.active_runs[run_key]
  if not run_rec then return end
  st.active_runs[run_key] = nil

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
  -- keeping the Rex session clutter-free and avoiding server block limits (skip if revealed on `blocked` or disabled in tests).
  local should_close_worker = (not cfg.settings or cfg.settings.auto_close_finished_workers ~= false)
    and (not cfg.settings or cfg.settings.auto_prompt_on_complete ~= false or cfg.settings.force_close_workers == true)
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

      -- 3) All fallbacks exhausted (or auto_fallback_on_quota disabled): preserve worktree & wait
      if run_rec.task_id and st.tasks[run_rec.task_id] then
        st.tasks[run_rec.task_id].status = "waiting"
      end
      local wmsg = string.format(
        "Worker '%s' (%s) exhausted quota on %s%s; worktree preserved at %s",
        run_rec.profile_name, run_rec.tool, tostring(run_rec.task_id or run_rec.role),
        retry_after and (" (retry at " .. retry_after .. ")") or "",
        tostring(run_rec.cwd or "-")
      )
      handoff.append_live_feed(rdir, "worker_quota", wmsg)
      state.set_waiting(
        st,
        "quota",
        wmsg,
        { "fallback", "skip", "abort" },
        run_rec.task_id
      )
      state.save(rdir, st)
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
      if run_rec.task_id and st.tasks[run_rec.task_id] then
        st.tasks[run_rec.task_id].status = "waiting"
      end
      state.set_waiting(st, "error", msg, { "retry", "escalate", "skip", "abort" }, run_rec.task_id)
      state.save(rdir, st)
    end
    return
  end

  if run_rec.phase == "code" then
    handle_code_done(ctx, run_rec)
  elseif run_rec.phase == "review" then
    handle_review_done(ctx, run_rec, parsed)
  elseif run_rec.phase == "triage" then
    handle_triage_done(ctx, run_rec, parsed)
  elseif run_rec.phase == "summary" then
    handle_summary_done(ctx, parsed)
  else
    state.save(rdir, st)
  end
end

function M.reconcile_once(ctx)
  local cfg, st, rdir = ctx.cfg, ctx.st, ctx.rdir
  -- Sync any external control-plane updates (override / CR / resume_conductor / resolve) immediately
  local disk_st = state.load(rdir)
  if disk_st then
    state.merge_control_updates(disk_st, st)
  end
  -- Check any pending conductor handover ACK (closes old Discuss pane once ACK arrives)
  if st.pending_handover then
    handoff.reconcile_pending_handover(rdir, st)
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

  -- 1c. Crash / orphan intermediate-state self-recovery:
  --     If wf_daemon restarted mid-pytest or mid-step, recover any task stuck in an intermediate
  --     status with NO live entry in st.active_runs so it NEVER hangs silently!
  local active_tids = {}
  for _, rec in pairs(st.active_runs or {}) do
    if rec and rec.task_id then active_tids[rec.task_id] = true end
  end
  for _, tid in ipairs(st.task_order or {}) do
    local t = st.tasks and st.tasks[tid]
    if t and not active_tids[tid] and not (t.escalated_block_id and t.escalated_block_id ~= "") and not t.waiting_human and not t.budget_blocked_run and not t.needs_reverify then
      if t.status == "verifying" or t.status == "merging" or t.status == "reviewing" or t.status == "triaging" then
        if not can_resume_task_now(st, cfg, t) then
          t.status = "waiting"
          t.needs_reverify = true
          t.reviewed_tree = nil
          t.verified_contract_version = nil
          state.record_event(st, "orphan_deferred", string.format("deferred orphaned %s verification until unfrozen/dependencies ready", tid), { task_id = tid })
          state.save(rdir, st)
        else
          t.status = "verifying"
          state.record_event(st, "orphan_recovered", string.format("resuming verification for orphaned %s (status=%s)", tid, tostring(t.status)))
          state.save(rdir, st)
          handle_code_done(ctx, {
            task_id = tid,
            round = math.max(1, tonumber(t.round) or 1),
            role = t.code_role or "code_complex",
            _refresh_brief = true,
          })
        end
      elseif t.status == "working" or t.status == "dispatched" or t.status == "conflict" then
        t.round = math.max(0, (tonumber(t.round) or 1) - 1)
        t.status = "pending"
        state.record_event(st, "orphan_recovered", string.format("re-queued orphaned %s (status was %s)", tid, tostring(t.status)))
        state.save(rdir, st)
      end
    end
  end

  -- Recover orphaned `summary` stage if daemon restarted before summary finished
  if st.stage == "summary" and count_active_runs(st) == 0 and not st.waiting_human and not st.conductor_paused and not st.pushed_back and not st.budget_blocked_run then
    st.stage = "working"
    state.save(rdir, st)
  end

  -- 1d. Resume any run-level or task-level step previously blocked by budget after extend_budget,
  -- or re-verify tasks whose verification/review contract changed via CR while paused.
  -- Keep budget_blocked_run intact on disk until spawn_wrapped_run succeeds and registers active_runs!
  if st.stage == "dispatch" or st.stage == "working" or st.stage == "summary" then
    if st.budget_blocked_run and not st.waiting_human and not st.freeze_dispatch and not has_active_run_for_task(st, nil) then
      local resume_opts = util.deepcopy(st.budget_blocked_run)
      local bphase = resume_opts.phase or resume_opts.role
      if bphase == "summary" then
        if not dag.all_done(st) then
          st.budget_blocked_run = nil
          if st.stage == "summary" then st.stage = "working" end
          state.save(rdir, st)
        elseif count_active_runs(st) == 0 and not st.conductor_paused then
          resume_opts.prompt = string.format(
            "Generate the final Markdown acceptance report for run %s.\nState file: `%s`\nSpec: `%s`\nClone dir: `%s`\nBranch: `%s`\nInclude task matrix, verification evidence, ALL rejected review findings with reasons, scope drift, lockfile changes, and merge recommendations.",
            st.run_id,
            state.state_path(rdir),
            tostring(st.spec_path or ""),
            tostring(st.clone_dir or ""),
            tostring(st.branch or "")
          )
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
          elseif (bphase == "review" or bphase == "triage") and is_stale_contract(t, resume_opts.contract_version) then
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

    -- 3. Check all tasks complete -> launch summary (HOLD if conductor is paused on quota or frozen!)
    if not st.conductor_paused and not st.freeze_dispatch and dag.all_done(st) and count_active_runs(st) == 0 and st.stage ~= "summary" and st.stage ~= "done" then
      st.stage = "summary"
      state.save(rdir, st)

      -- Optional full acceptance test in clone_dir
      local pcfg = config.load_project_config(cfg, st.project)
      if pcfg and pcfg.test_cmd then
        run_shell_check_timed(ctx, st.clone_dir, pcfg.test_cmd, util.join_path(rdir, "acceptance-test.log"), 900)
      end

      local prompt = string.format(
        "Generate the final Markdown acceptance report for run %s.\nState file: `%s`\nSpec: `%s`\nClone dir: `%s`\nBranch: `%s`\nInclude task matrix, verification evidence, ALL rejected review findings with reasons, scope drift, lockfile changes, and merge recommendations.",
        st.run_id,
        state.state_path(rdir),
        tostring(st.spec_path or ""),
        tostring(st.clone_dir or ""),
        tostring(st.branch or "")
      )
      spawn_wrapped_run(ctx, {
        role = "summary",
        phase = "summary",
        round = 1,
        cwd = st.clone_dir,
        access = "read-only",
        prompt = prompt,
      })
    end
  end

  -- 3b. ZERO-SILENT-STOP WATCHDOG:
  --     If NOTHING is running (`active_runs == 0` & no Escalate pane) and the project is NOT done/aborted,
  --     `waiting_human` MUST be true so Layer 4 proactively notifies the Conductor / User!
  if count_active_runs(st) == 0
    and not has_active_escalate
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
      -- Reload state in case an external action (wf_override / wf_cr / wf_resolve_gate) updated it
      local fresh = state.load(rdir)
      if fresh then ctx.st = fresh end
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
M.handle_summary_done = handle_summary_done
M.handle_run_finished = handle_run_finished

return M
