-- File-backed workflow state store with atomic writes, PID locking, and audit log.
-- Single source of truth lives on disk at <cache_root>/<project>/<work>/state.json.

local util = require("util")

local M = {}

M.SCHEMA_VERSION = 2

function M.run_dir(cfg, project_name, work_name)
  local cache_root = util.expand_home((cfg.settings and cfg.settings.cache_root) or "~/.aiworkflow")
  return util.join_path(cache_root, project_name, work_name)
end

function M.project_cache_dir(cfg, project_name)
  local cache_root = util.expand_home((cfg.settings and cfg.settings.cache_root) or "~/.aiworkflow")
  return util.join_path(cache_root, project_name)
end

function M.state_path(rdir)
  return util.join_path(rdir, "state.json")
end

function M.lock_path(rdir)
  return util.join_path(rdir, "daemon.lock")
end

function M.task_dir(rdir, task_id)
  return util.join_path(rdir, "tasks", task_id)
end

function M.new_state(opts)
  local now = util.now_iso()
  return {
    schema_version = M.SCHEMA_VERSION,
    run_id = opts.project .. "/" .. opts.work,
    project = opts.project,
    work = opts.work,
    host = opts.host or "local",
    origin_repo = opts.origin_repo,
    clone_dir = opts.clone_dir,
    cloned = (opts.cloned ~= nil) and (opts.cloned == true) or (opts.clone_dir ~= nil),
    is_git = (opts.is_git ~= false),
    base_branch = opts.base_branch,
    branch = opts.branch,
    docs_dir = opts.docs_dir or ("docs/" .. opts.work),
    spec_path = opts.spec_path,
    spec_version = 1,
    session_id = opts.session_id,
    discuss_block_id = opts.discuss_block_id,
    discuss_window_id = opts.discuss_window_id,
    stage = "intake", -- intake|discuss|plan|dispatch|working|verify|summary|done|aborted
    conductor_paused = false,
    conductor_profile_locked = nil,
    pending_conductor_reports = {},
    freeze_dispatch = false,
    freeze_reason = nil,
    waiting_human = false,
    waiting_reason = nil,
    waiting_kind = nil, -- gate|quota|spec_change|thrashing|max_rounds|conflict|blocked|budget|error
    waiting_options = {},
    last_conductor_notify_key = nil,
    conductor_notify_state = nil,
    last_fallback_alert_key = nil,
    created_at = now,
    created_epoch = os.time(),
    busy_seconds = 0,
    budget_bonus = { invocations = 0, seconds = 0 },
    updated_at = now,
    control_seq = 0,
    total_invocations = 0,
    exhausted_profiles = {}, -- profile_name -> { at, retry_after, reason }
    overrides = {},          -- role_name -> profile_name or { tool, model, effort }
    changes = {},            -- CR records
    tasks = {},              -- task_id -> task record
    task_order = {},         -- ordered task IDs
    active_runs = {},        -- run_key -> active pane/meta tracking
    events = {},             -- bounded audit trail (last 100 entries)
    warnings = {},
    summary_path = nil,
  }
end

function M.record_event(st, kind, msg, data)
  st.events = st.events or {}
  st.events[#st.events + 1] = {
    at = util.now_iso(),
    kind = kind,
    msg = msg,
    data = data,
  }
  if #st.events > 100 then
    local trimmed = {}
    for i = #st.events - 99, #st.events do
      trimmed[#trimmed + 1] = st.events[i]
    end
    st.events = trimmed
  end
end

local function wlock_dir(rdir)
  return util.join_path(rdir, ".state.wlock")
end

local function acquire_wlock(rdir)
  local ld = wlock_dir(rdir)
  util.mkdir_p(rdir)
  for attempt = 1, 25 do
    local r = rex.exec({ "mkdir", ld })
    if r and r.ok then return true end
    if attempt == 15 then
      -- Break stale write lock older than a couple seconds
      rex.exec({ "rm", "-rf", ld })
    else
      if rex.sleep then rex.sleep(0.04) else rex.exec({ "sleep", "0.04" }) end
    end
  end
  return false
end

local function release_wlock(rdir)
  rex.exec({ "rmdir", wlock_dir(rdir) })
end

-- Merge concurrent control-plane updates from disk_st into an in-flight daemon mem_st
-- so long-running test/git steps in wf_daemon never clobber user overrides, CRs, or gate resolutions.
function M.merge_control_updates(disk_st, mem_st)
  if type(disk_st) ~= "table" or type(mem_st) ~= "table" then return mem_st end
  local dseq = tonumber(disk_st.control_seq) or 0
  local mseq = tonumber(mem_st.control_seq) or 0
  if dseq <= mseq then return mem_st end

  mem_st.overrides = util.deepcopy(disk_st.overrides or {})
  if disk_st.discuss_block_id ~= nil then mem_st.discuss_block_id = disk_st.discuss_block_id end
  if disk_st.discuss_window_id ~= nil then mem_st.discuss_window_id = disk_st.discuss_window_id end
  if disk_st.session_id ~= nil then mem_st.session_id = disk_st.session_id end
  mem_st.pending_handover = util.deepcopy(disk_st.pending_handover)
  mem_st.conductor_paused = disk_st.conductor_paused == true
  mem_st.conductor_profile_locked = disk_st.conductor_profile_locked
  if disk_st.conductor_paused == false then
    mem_st.pending_conductor_reports = util.deepcopy(disk_st.pending_conductor_reports or {})
  end
  mem_st.freeze_dispatch = disk_st.freeze_dispatch == true
  mem_st.freeze_reason = disk_st.freeze_reason
  if (tonumber(disk_st.spec_version) or 1) > (tonumber(mem_st.spec_version) or 1) then
    mem_st.spec_version = disk_st.spec_version
  end
  if disk_st.spec_path ~= nil then
    mem_st.spec_path = disk_st.spec_path
  end
  if type(disk_st.changes) == "table" and #disk_st.changes > #(mem_st.changes or {}) then
    mem_st.changes = util.deepcopy(disk_st.changes)
  end
  if disk_st.stage == "aborted" or disk_st.stage == "done" then
    mem_st.stage = disk_st.stage
  elseif mem_st.stage == "summary" and disk_st.stage == "working" then
    mem_st.stage = "working"
    mem_st.summary_path = disk_st.summary_path
  end

  -- Preserve active runtime accumulation and sync control-plane budget extensions
  mem_st.busy_seconds = math.max(tonumber(mem_st.busy_seconds) or 0, tonumber(disk_st.busy_seconds) or 0)
  if type(disk_st.budget_bonus) == "table" then
    mem_st.budget_bonus = {
      invocations = tonumber(disk_st.budget_bonus.invocations) or 0,
      seconds = tonumber(disk_st.budget_bonus.seconds) or 0,
    }
  end
  if disk_st.budget_blocked_run == nil and (
    mem_st.stage == "working"
    or mem_st.stage == "aborted"
    or (mem_st.waiting_human and not disk_st.waiting_human)
  ) then
    mem_st.budget_blocked_run = nil
  end

  -- Sync exhausted_profiles from disk when a control action updated/cleared quota flags
  mem_st.exhausted_profiles = util.deepcopy(disk_st.exhausted_profiles or {})

  -- Preserve conductor-switch preemption markers on in-flight active_runs
  for rkey, drec in pairs(disk_st.active_runs or {}) do
    local mrec = mem_st.active_runs and mem_st.active_runs[rkey]
    if mrec and type(drec) == "table" and drec.preempted_by_conductor_switch then
      mrec.preempted_by_conductor_switch = true
    end
  end

  -- Sync newly added tasks & plan ordering from control-plane CR plan updates
  mem_st.tasks = mem_st.tasks or {}
  if type(disk_st.task_order) == "table" and #disk_st.task_order > 0 then
    local order_changed = (#(mem_st.task_order or {}) ~= #disk_st.task_order)
    if not order_changed then
      for i = 1, #disk_st.task_order do
        if mem_st.task_order[i] ~= disk_st.task_order[i] then
          order_changed = true
          break
        end
      end
    end
    if order_changed then
      mem_st.task_order = util.deepcopy(disk_st.task_order)
    end
  end

  -- Preserve per-task user overrides / skip / retry / unfreeze / extend_budget / CR plan updates
  local cleared_any_task_waiting = false
  for tid, dt in pairs(disk_st.tasks or {}) do
    local mt = mem_st.tasks[tid]
    if not mt and type(dt) == "table" then
      mem_st.tasks[tid] = util.deepcopy(dt)
    elseif mt and type(dt) == "table" then
      -- Sync control-plane plan contract fields (accept_cmd/test_points/description/owns/depends_on)
      if dt.title ~= nil then mt.title = dt.title end
      if dt.description ~= nil then mt.description = dt.description end
      if dt.complexity ~= nil then mt.complexity = dt.complexity end
      if type(dt.owns) == "table" then mt.owns = util.deepcopy(dt.owns) end
      if type(dt.test_points) == "table" then mt.test_points = util.deepcopy(dt.test_points) end
      if type(dt.depends_on) == "table" then mt.depends_on = util.deepcopy(dt.depends_on) end
      if dt.accept_cmd ~= nil then mt.accept_cmd = dt.accept_cmd end
      if dt.touches_lockfile == true then
        mt.touches_lockfile = true
      elseif dt.touches_lockfile == false and #(mt.lockfiles_changed or {}) == 0 then
        mt.touches_lockfile = false
      end
      local d_cv = tonumber(dt.contract_version) or 1
      local m_cv = tonumber(mt.contract_version) or 1
      if d_cv > m_cv then
        mt.contract_version = d_cv
        mt.reviewed_tree = nil
        mt.verified_contract_version = nil
        mt.tree_mismatch_count = 0
        local mbphase = mt.budget_blocked_run and (mt.budget_blocked_run.phase or mt.budget_blocked_run.role)
        if dt.needs_reverify == true
          or mt.status == "verifying"
          or mt.status == "reviewing"
          or mt.status == "triaging"
          or mt.status == "merging"
          or mt.status == "awaiting_conductor"
          or mbphase == "review"
          or mbphase == "triage"
        then
          mt.needs_reverify = true
          if mbphase == "review" or mbphase == "triage" then
            mt.budget_blocked_run = nil
          end
          if mt.status == "awaiting_conductor" then
            mt.awaiting_step = nil
            mt.awaiting_prompt = nil
            mt.awaiting_review_path = nil
            mt.awaiting_contract_version = nil
          end
        end
      end
      if dt.needs_reverify == true and (d_cv > m_cv or mt.status ~= "verifying") then
        mt.needs_reverify = true
        mt.reviewed_tree = nil
        mt.verified_contract_version = nil
        mt.budget_blocked_run = util.deepcopy(dt.budget_blocked_run)
      end
      if dt.override ~= nil then mt.override = dt.override end
      if dt.escalated_block_id ~= nil then
        mt.escalated_block_id = dt.escalated_block_id
        if dt.escalated_block_id ~= "" and dt.budget_blocked_run == nil then
          mt.budget_blocked_run = nil
        end
        if dt.escalated_block_id ~= "" and dt.needs_reverify == nil then
          mt.needs_reverify = nil
        end
      end
      if dt.escalated_meta_path ~= nil then mt.escalated_meta_path = dt.escalated_meta_path end
      if dt.status == "skipped" then
        if mt.waiting_human then cleared_any_task_waiting = true end
        mt.status = "skipped"
        mt.waiting_human = false
        mt.waiting_kind = nil
        mt.waiting_reason = nil
        mt.waiting_options = {}
        mt.budget_blocked_run = nil
        mt.needs_reverify = nil
        mt.pending_rework_context = nil
      elseif mt.waiting_human and not dt.waiting_human then
        cleared_any_task_waiting = true
        mt.status = dt.status
        mt.round = dt.round
        mt.error_signatures = util.deepcopy(dt.error_signatures or {})
        mt.waiting_human = false
        mt.waiting_kind = nil
        mt.waiting_reason = nil
        mt.waiting_options = {}
        mt.budget_blocked_run = util.deepcopy(dt.budget_blocked_run)
        mt.needs_reverify = dt.needs_reverify
        mt.pending_rework_context = dt.pending_rework_context
        mt.spec_change_notice = dt.spec_change_notice
        mt.spec_change_round = dt.spec_change_round
        mt.spec_change_result_path = dt.spec_change_result_path
        mt.spec_change_test_log = dt.spec_change_test_log
      end
    end
  end

  -- Reconcile top-level waiting flag
  if disk_st.waiting_human and (disk_st.waiting_kind == "spec_change" or cleared_any_task_waiting) then
    mem_st.waiting_human = true
    mem_st.waiting_kind = disk_st.waiting_kind
    mem_st.waiting_reason = disk_st.waiting_reason
    mem_st.waiting_options = util.deepcopy(disk_st.waiting_options or {})
    if cleared_any_task_waiting then
      mem_st.last_conductor_notify_key = nil
      mem_st.conductor_notify_state = nil
      mem_st.last_fallback_alert_key = nil
    end
  elseif mem_st.waiting_human and not disk_st.waiting_human then
    M.clear_waiting(mem_st)
    mem_st.last_conductor_notify_key = nil
    mem_st.conductor_notify_state = nil
    mem_st.last_fallback_alert_key = nil
  end

  mem_st.control_seq = dseq
  return mem_st
end

local STATE_JSON_SHAPE = {
  arrays = {
    "pending_conductor_reports",
    "waiting_options",
    "changes",
    "changes.*.impact.completed_affected",
    "changes.*.impact.active_affected",
    "changes.*.impact.pending_affected",
    "changes.*.impact.downstream",
    "changes.*.completed_affected",
    "changes.*.active_affected",
    "changes.*.pending_affected",
    "changes.*.downstream",
    "task_order",
    "events",
    "warnings",
    "tasks.*.depends_on",
    "tasks.*.owns",
    "tasks.*.test_points",
    "tasks.*.waiting_options",
    "tasks.*.error_signatures",
    "tasks.*.lockfiles_changed",
    "tasks.*.rejected_findings",
    "tasks.*.run_history",
    "tasks.*.scope_drift",
    "tasks.*.budget_blocked_run.extra_add_dirs",
    "budget_blocked_run.extra_add_dirs",
    "active_runs.*.extra_add_dirs",
    "active_runs.*.blocked_intervals",
  },
}

function M.save(rdir, st, opts)
  opts = opts or {}
  local locked = acquire_wlock(rdir)
  local sp = M.state_path(rdir)
  if util.file_exists(sp) then
    local disk_st = util.read_json(sp)
    if type(disk_st) == "table" then
      if opts.is_control then
        local base_seq = math.max(tonumber(st.control_seq) or 0, tonumber(disk_st.control_seq) or 0)
        st.control_seq = base_seq + 1
      else
        M.merge_control_updates(disk_st, st)
      end
    elseif opts.is_control then
      st.control_seq = (tonumber(st.control_seq) or 0) + 1
    end
  elseif opts.is_control then
    st.control_seq = (tonumber(st.control_seq) or 0) + 1
  end

  st.updated_at = util.now_iso()
  local ok, err = util.write_json(sp, st, true, STATE_JSON_SHAPE)
  if locked then release_wlock(rdir) end
  return ok, err
end

function M.load(rdir)
  local st, err = util.read_json(M.state_path(rdir))
  if not st then return nil, err end
  st.tasks = st.tasks or {}
  st.task_order = st.task_order or {}
  st.active_runs = st.active_runs or {}
  st.overrides = st.overrides or {}
  st.exhausted_profiles = st.exhausted_profiles or {}
  st.changes = st.changes or {}
  st.events = st.events or {}
  st.warnings = st.warnings or {}
  st.busy_seconds = tonumber(st.busy_seconds) or 0
  if type(st.budget_bonus) ~= "table" then
    st.budget_bonus = { invocations = 0, seconds = 0 }
  else
    st.budget_bonus.invocations = tonumber(st.budget_bonus.invocations) or 0
    st.budget_bonus.seconds = tonumber(st.budget_bonus.seconds) or 0
  end
  return st
end

function M.list_runs(cfg, opts)
  opts = opts or {}
  local include_v1 = opts.include_v1 == true
  local cache_root = util.expand_home((cfg.settings and cfg.settings.cache_root) or "~/.aiworkflow")
  local runs = {}
  for _, proj in ipairs(util.list_dir(cache_root)) do
    local pdir = util.join_path(cache_root, proj)
    for _, work in ipairs(util.list_dir(pdir)) do
      local rdir = util.join_path(pdir, work)
      local sp = M.state_path(rdir)
      if util.file_exists(sp) then
        local st = M.load(rdir)
        if st and (include_v1 or st.schema_version == M.SCHEMA_VERSION) then
          runs[#runs + 1] = { rdir = rdir, state = st }
        end
      end
    end
  end
  table.sort(runs, function(a, b)
    return (a.state.updated_at or "") > (b.state.updated_at or "")
  end)
  return runs
end

function M.acquire_lock(rdir)
  local lp = M.lock_path(rdir)
  if util.file_exists(lp) then
    local existing = util.read_json(lp)
    if existing and existing.pid and util.is_pid_alive(existing.pid) then
      return nil, "daemon already running (pid " .. tostring(existing.pid) .. ")"
    end
  end
  -- Best-effort current PID via `sh -c 'echo $PPID'`
  local pr = rex.exec({ "sh", "-c", "echo $PPID" })
  local pid = pr and pr.ok and tonumber(util.trim(pr.stdout)) or 0
  local ok, err = util.write_json(lp, {
    pid = pid,
    started_at = util.now_iso(),
  }, false)
  if not ok then return nil, err end
  return true
end

function M.release_lock(rdir)
  os.remove(M.lock_path(rdir))
end

function M.set_waiting(st, kind, reason, options, task_id)
  if task_id and st.tasks[task_id] then
    local t = st.tasks[task_id]
    t.waiting_human = true
    t.waiting_kind = kind
    t.waiting_reason = reason
    t.waiting_options = options or {}
  end
  st.waiting_human = true
  st.waiting_kind = kind
  st.waiting_reason = reason
  st.waiting_options = options or {}
  M.record_event(st, "waiting", reason, { kind = kind, task_id = task_id })
end

function M.clear_waiting(st, task_id)
  if task_id and st.tasks[task_id] then
    local t = st.tasks[task_id]
    t.waiting_human = false
    t.waiting_kind = nil
    t.waiting_reason = nil
    t.waiting_options = {}
  end
  -- Check if any other task is still waiting
  local still_waiting = nil
  for _, tid in ipairs(st.task_order or {}) do
    local t = st.tasks[tid]
    if t and t.waiting_human then
      still_waiting = t
      break
    end
  end
  if still_waiting then
    st.waiting_human = true
    st.waiting_kind = still_waiting.waiting_kind
    st.waiting_reason = still_waiting.waiting_reason
    st.waiting_options = still_waiting.waiting_options or {}
  else
    st.waiting_human = false
    st.waiting_kind = nil
    st.waiting_reason = nil
    st.waiting_options = {}
    st.last_conductor_notify_key = nil
    st.conductor_notify_state = nil
    st.last_fallback_alert_key = nil
  end
end

-- Build a concise human-readable dashboard string
function M.format_status(st)
  local lines = {}
  local mode_tag = (st.is_git == false) and " [discuss-only]" or ""
  local status_line = string.format("%s  stage=%s  branch=%s%s", st.run_id, st.stage, st.branch or "-", mode_tag)
  if st.conductor_paused then
    status_line = status_line .. "  [CONDUCTOR PAUSED (switch locked): " .. tostring(st.conductor_profile_locked or "quota") .. "]"
  end
  if st.freeze_dispatch then
    status_line = status_line .. "  [FROZEN: " .. tostring(st.freeze_reason or "spec_change") .. "]"
  end
  if st.waiting_human then
    status_line = status_line .. "  [WAITING: " .. tostring(st.waiting_kind) .. " - " .. tostring(st.waiting_reason) .. "]"
  end
  lines[#lines + 1] = status_line
  local where = st.clone_dir or (tostring(st.origin_repo or "-") .. " (not cloned yet)")
  lines[#lines + 1] = string.format("cwd=%s  invocations=%d  spec=v%d", where, st.total_invocations or 0, st.spec_version or 1)

  if #st.task_order > 0 then
    lines[#lines + 1] = "ID   STATUS      ROUND  COMPLEX  ROLE/PROFILE             TITLE"
    for _, tid in ipairs(st.task_order) do
      local t = st.tasks[tid]
      if t then
        local prof = t.last_profile or t.profile or "-"
        local flag = t.waiting_human and "!" or " "
        lines[#lines + 1] = string.format(
          "%s%-3s %-11s %-6d %-8s %-24s %s",
          flag,
          tid,
          t.status or "pending",
          t.round or 0,
          t.complexity or "-",
          tostring(prof):sub(1, 24),
          t.title or ""
        )
      end
    end
  end
  return table.concat(lines, "\n")
end

return M
