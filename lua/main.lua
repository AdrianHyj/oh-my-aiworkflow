-- Entrypoint for `rex do lua/main.lua cmd=<command> ...`
-- Dispatches CLI & daemon commands cleanly using pure Lua 5.1 modules.

local script_path = debug.getinfo(1, "S").source
if script_path:sub(1, 1) == "@" then script_path = script_path:sub(2) end
local lua_dir = script_path:match("^(.*)/[^/]+$") or "."
local default_repo_root = lua_dir:match("^(.*)/[^/]+$") or lua_dir

local lua_glob = lua_dir .. "/?.lua"
if not package.path:find(lua_glob, 1, true) then
  package.path = lua_glob .. ";" .. package.path
end

local util = require("util")
local config = require("config")
local state = require("state")
local dag = require("dag")
local git = require("git")
local agent = require("agent")
local verify = require("verify")
local rexc = require("rex_compat")
local daemon = require("daemon")
local handoff = require("handoff")
local board = require("board")
local stream_view = require("stream_view")
local delivery = require("delivery")

local args = rex.args or {}
local repo_root = args.repo_root or default_repo_root
local cmd = args.cmd or "help"

local function must(val, err)
  if val == nil or val == false then error(tostring(err or "operation failed"), 0) end
  return val
end

local cfg = must(config.load_models(repo_root))

local function resolve_run_dir()
  if args.run_dir and args.run_dir ~= "" then
    return args.run_dir
  end
  if args.project and args.work then
    return state.run_dir(cfg, args.project, args.work)
  end
  error("missing run_dir (or project + work)", 0)
end

local function string_list_equal(a, b)
  a = type(a) == "table" and a or {}
  b = type(b) == "table" and b or {}
  if #a ~= #b then return false end
  for i = 1, #a do
    if tostring(a[i]) ~= tostring(b[i]) then return false end
  end
  return true
end

local function string_set_equal(a, b)
  a = type(a) == "table" and a or {}
  b = type(b) == "table" and b or {}
  if #a ~= #b then return false end
  local sa, sb = {}, {}
  for i = 1, #a do sa[i] = tostring(a[i]) end
  for i = 1, #b do sb[i] = tostring(b[i]) end
  table.sort(sa)
  table.sort(sb)
  for i = 1, #sa do
    if sa[i] ~= sb[i] then return false end
  end
  return true
end

local function task_contract_changed(old, new_t)
  if type(old) ~= "table" or type(new_t) ~= "table" then return false end
  if tostring(old.title or "") ~= tostring(new_t.title or "") then return true end
  if tostring(old.accept_cmd or "") ~= tostring(new_t.accept_cmd or "") then return true end
  if tostring(old.description or "") ~= tostring(new_t.description or "") then return true end
  if not string_list_equal(old.test_points, new_t.test_points) then return true end
  if not string_list_equal(old.owns, new_t.owns) then return true end
  if not string_set_equal(old.depends_on, new_t.depends_on) then return true end
  return false
end

local function sync_plan_into_state(rdir, st, plan_path)
  local plan = must(util.read_json(plan_path))
  local valid, errs = dag.validate_plan(plan)
  if not valid then
    error("plan validation failed:\n- " .. table.concat(errs, "\n- "), 0)
  end

  local prev_tasks = st.tasks or {}
  local is_midflight = st.cloned == true and (
    st.stage == "dispatch" or st.stage == "working" or st.stage == "verify" or st.stage == "summary"
  )
  st.tasks = {}
  st.task_order = {}
  local lock_pats = (cfg.settings and cfg.settings.lockfile_patterns) or {}
  for _, t in ipairs(plan.tasks) do
    local entry = util.deepcopy(t)
    local old = is_midflight and prev_tasks[t.id] or nil
    if old then
      -- Preserve runtime progress, worktree, and completed status across mid-run CR / spec_change plan updates!
      entry.status = old.status or "pending"
      entry.round = old.round or 0
      entry.merged_sha = old.merged_sha
      entry.completed_at = old.completed_at
      entry.worktree_slot = old.worktree_slot
      entry.worktree_dir = old.worktree_dir
      entry.task_branch = old.task_branch
      entry.base_sha = old.base_sha
      entry.coder_profile = old.coder_profile
      entry.coder_tool = old.coder_tool
      entry.last_profile = old.last_profile
      entry.last_tool = old.last_tool
      entry.last_model = old.last_model
      entry.last_session_id = old.last_session_id
      entry.code_role = old.code_role
      entry.override = old.override
      entry.error_signatures = old.error_signatures
      entry.run_history = old.run_history
      entry.reviewed_tree = old.reviewed_tree
      entry.contract_version = tonumber(old.contract_version) or 1
      entry.verified_contract_version = old.verified_contract_version
      entry.brief_contract_version = old.brief_contract_version
      entry.brief_spec_path = old.brief_spec_path
      entry.current_brief_context = old.current_brief_context
      entry.current_brief_round = old.current_brief_round
      entry.tree_mismatch_count = old.tree_mismatch_count
      entry.tree_mismatch_round = old.tree_mismatch_round
      entry.needs_merge_test = old.needs_merge_test
      entry.rejected_findings = old.rejected_findings
      entry.waiting_human = old.waiting_human
      entry.waiting_kind = old.waiting_kind
      entry.waiting_reason = old.waiting_reason
      entry.waiting_options = old.waiting_options
      entry.waiting_phase = old.waiting_phase
      entry.waiting_role = old.waiting_role
      entry.arbiter_intervened = old.arbiter_intervened
      entry.arbiter_round = old.arbiter_round
      entry.arbiter_decision = old.arbiter_decision
      entry.arbiter_review_mode = old.arbiter_review_mode
      entry.arbiter_report_path = old.arbiter_report_path
      entry.arbiter_json_path = old.arbiter_json_path
      entry.arbiter_ratchet_suggestion = old.arbiter_ratchet_suggestion
      entry.max_rounds_override = old.max_rounds_override
      entry.locked_convergence = old.locked_convergence
      entry.locked_delta_files = old.locked_delta_files
      entry.locked_target_drift = old.locked_target_drift
      entry.awaiting_step = old.awaiting_step
      entry.awaiting_round = old.awaiting_round
      entry.awaiting_prompt = old.awaiting_prompt
      entry.awaiting_review_path = old.awaiting_review_path
      entry.awaiting_contract_version = old.awaiting_contract_version
      entry.escalated_block_id = old.escalated_block_id
      entry.escalated_meta_path = old.escalated_meta_path
      entry.spec_change_notice = old.spec_change_notice
      entry.spec_change_round = old.spec_change_round
      entry.spec_change_result_path = old.spec_change_result_path
      entry.spec_change_test_log = old.spec_change_test_log
      entry.worker_spec_change_notice = old.worker_spec_change_notice
      entry.worker_spec_change_round = old.worker_spec_change_round
      entry.pending_rework_context = old.pending_rework_context
      entry.budget_blocked_run = old.budget_blocked_run
      entry.needs_reverify = old.needs_reverify
      entry.scope_drift = nil
      if old.status ~= "done" and old.status ~= "skipped" and task_contract_changed(old, entry) then
        -- Verification/review contract changed via mid-run plan update:
        -- bump contract_version, invalidate stale reviewed_tree, and require re-verification
        -- for any task that already entered verification/review/triage/merge/awaiting_conductor
        -- or has a pending review/triage budget resume.
        entry.contract_version = (tonumber(old.contract_version) or 1) + 1
        entry.reviewed_tree = nil
        entry.verified_contract_version = nil
        entry.tree_mismatch_count = 0
        local bphase = old.budget_blocked_run and (old.budget_blocked_run.phase or old.budget_blocked_run.role)
        local post_code = (
          old.status == "verifying"
          or old.status == "reviewing"
          or old.status == "triaging"
          or old.status == "arbitrating"
          or old.status == "merging"
          or old.status == "awaiting_conductor"
          or bphase == "review"
          or bphase == "triage"
          or bphase == "review_arbiter"
          or (type(old.reviewed_tree) == "string" and old.reviewed_tree ~= "")
          or old.needs_reverify == true
        )
        if post_code then
          entry.needs_reverify = true
          if bphase == "review" or bphase == "triage" or bphase == "review_arbiter" then
            entry.budget_blocked_run = nil
          end
          if old.status == "awaiting_conductor" then
            entry.awaiting_step = nil
            entry.awaiting_prompt = nil
            entry.awaiting_review_path = nil
            entry.awaiting_contract_version = nil
          end
        end
      end
    else
      entry.status = "pending"
      entry.round = 0
      entry.contract_version = 1
    end
    entry.touches_lockfile = dag.task_touches_lockfile(entry, lock_pats)
    st.tasks[t.id] = entry
    st.task_order[#st.task_order + 1] = t.id
  end

  if is_midflight and not dag.all_done(st) then
    st.acceptance = nil
    st.delivery_acceptances = {}
    if type(st.pending_push_sha) == "string" and st.pending_push_sha ~= "" then
      if st.is_git ~= false and st.origin_repo and st.branch then
        local orig_sha = git.ref_sha(st.origin_repo, "refs/heads/" .. st.branch)
        if orig_sha and orig_sha == st.pending_push_sha then
          st.landed_push_sha = st.pending_push_sha
        end
      end
      st.pending_push_sha = nil
      st.pending_push_token = nil
      st.pending_push_owner = nil
    end
    if st.stage == "summary" then
      -- New or unfinished tasks added while paused at summary: clear stale summary resume
      -- and return to working so unfinished tasks execute before any summary/push-back.
      st.stage = "working"
      st.summary_path = nil
      if st.budget_blocked_run then
        local rphase = st.budget_blocked_run.phase or st.budget_blocked_run.role
        if rphase == "summary" then
          st.budget_blocked_run = nil
        end
      end
    end
  end

  if st.cloned and st.clone_dir and util.file_exists(util.join_path(st.clone_dir, ".git")) then
    local rel_plan = util.join_path(st.docs_dir or ("docs/" .. st.work), "02-plan.json")
    local dst_plan = util.join_path(st.clone_dir, rel_plan)
    if util.normalize_path(plan_path) ~= util.normalize_path(dst_plan) then
      local raw_plan = util.read_file(plan_path)
      if raw_plan then util.atomic_write(dst_plan, raw_plan) end
    end
    st.plan_path = dst_plan
    local cache_spec = util.join_path(rdir, "01-spec.md")
    local dst_spec = util.join_path(st.clone_dir, util.join_path(st.docs_dir or ("docs/" .. st.work), "01-spec.md"))
    if util.file_exists(cache_spec) and util.normalize_path(cache_spec) ~= util.normalize_path(dst_spec) then
      local raw_spec = util.read_file(cache_spec)
      if raw_spec then util.atomic_write(dst_spec, raw_spec) end
      st.spec_path = dst_spec
    end
  else
    st.plan_path = plan_path
    st.stage = "plan"
  end
  return #st.task_order
end

local function clear_pending_push_on_control_change(st)
  if type(st) ~= "table" then return end
  if type(st.pending_push_sha) == "string" and st.pending_push_sha ~= "" then
    if st.is_git ~= false and st.origin_repo and st.branch then
      local orig_sha = git.ref_sha(st.origin_repo, "refs/heads/" .. st.branch)
      if orig_sha and orig_sha == st.pending_push_sha then
        st.landed_push_sha = st.pending_push_sha
      end
    end
  end
  st.pending_push_sha = nil
  st.pending_push_token = nil
  st.pending_push_owner = nil
end

local function save_control(rdir, st)
  return state.save(rdir, st, { is_control = true })
end

local function is_session_alive(session_id)
  if not session_id or session_id == "" then return false end
  local sres = rexc.list_sessions()
  for _, s in ipairs((sres and sres.sessions) or {}) do
    if s.session_id == session_id then return true end
  end
  return false
end

local function build_recovery_discuss_cmd(rdir, st)
  local cur_cond = (st.overrides and st.overrides.discuss)
    or (cfg.roles.discuss and cfg.roles.discuss.profile)
    or "claude_opus"
  local prof = must(agent.resolve_profile(cfg, st, "discuss", nil, { profile_name = cur_cond, ignore_exhausted = true }))
  local discuss_cwd = (st.cloned and st.clone_dir and util.file_exists(st.clone_dir)) and st.clone_dir or st.origin_repo
  local bundle = handoff.capture_and_build_bundle(cfg, rdir, st, cur_cond, cur_cond, {})
  local mode_note = (st.is_git ~= false)
    and ((st.cloned and st.clone_dir)
      and ("模式：已恢复本地工作区 `" .. st.clone_dir .. "`（分支 " .. tostring(st.branch) .. "，stage=" .. tostring(st.stage) .. "）")
      or ("模式：原目录讨论（勿改代码；plan 审批后 clone 至 ~/aiw/" .. tostring(st.project) .. "/" .. tostring(st.work) .. "，分支 " .. tostring(st.branch) .. "）"))
    or "模式：纯需求讨论（非 git，无 clone/代码改动）"
  local resume_note = "工作区已重新打开并恢复现场。请先阅读现场恢复包、Spec 与 state.json，向用户简明汇报当前保留的任务进度与待拍板事项，待用户确认后再继续推进（本次属于关闭窗口后重开恢复，无需写交接确认文件）。"
  local init_prompt = agent.compose_prompt(cfg, "discuss", table.concat({
    mode_note,
    "现场恢复包: " .. bundle.handoff_path,
    "实时反馈流: " .. bundle.live_feed_path,
    "Spec: " .. tostring(st.spec_path),
    "Run dir: " .. rdir,
    resume_note,
  }, "\n"))
  local argv = must(agent.build_interactive_cmd(prof, {
    cwd = discuss_cwd,
    add_dirs = { state.project_cache_dir(cfg, st.project), rdir },
    prompt = init_prompt,
  }))
  local tab_label = tostring(st.work) .. " : Discuss"
  local wrapped = agent.wrap_command(cfg, {
    role = "discuss",
    title = tab_label,
    cwd = discuss_cwd,
    interactive = true,
  }, argv)
  return wrapped, discuss_cwd, tab_label, tostring(st.work) .. " : discuss", bundle.handoff_path
end

-- Ensure `st.session_id` (and optionally `<work> : Discuss`) is alive, recreating the dedicated
-- `<work> · <project>` workspace seamlessly if the user previously closed its Rex session!
local function ensure_run_workspace_alive(rdir, st, opts)
  opts = opts or {}
  local alive = is_session_alive(st.session_id)
  local interactive_ok = (opts.spawn_discuss ~= false)
    and ((cfg.settings and cfg.settings.auto_prompt_on_complete ~= false) or opts.force_interactive == true)
  local reopened_session = false
  local reopened_discuss = false
  local handoff_path = nil

  if not alive then
    local ws_label = tostring(st.work) .. " · " .. tostring(st.project)
    local discuss_cwd = (st.cloned and st.clone_dir and util.file_exists(st.clone_dir)) and st.clone_dir or st.origin_repo
    local tab_label = tostring(st.work) .. " : Discuss"
    local block_label = tostring(st.work) .. " : discuss"
    local wrapped = nil
    if interactive_ok then
      wrapped, discuss_cwd, tab_label, block_label, handoff_path = build_recovery_discuss_cmd(rdir, st)
      reopened_discuss = true
    end
    local sess = must(rexc.create_session(ws_label, discuss_cwd, tab_label, {
      command = wrapped,
      keep_open = true,
    }))
    st.session_id = sess.session_id
    st.discuss_window_id = sess.initial_windows and sess.initial_windows[1] and sess.initial_windows[1].window_id or nil
    st.discuss_block_id = sess.initial_windows and sess.initial_windows[1] and sess.initial_windows[1].block_ids and sess.initial_windows[1].block_ids[1] or nil
    if st.discuss_block_id then
      pcall(function()
        rexc.ensure_attached(st.session_id)
        rex.session.set_block_label{ session_id = st.session_id, block_id = st.discuss_block_id, label = block_label }
      end)
    end
    reopened_session = true
    state.record_event(st, "workspace_reopened", "recreated closed workspace " .. ws_label .. " (" .. tostring(st.session_id) .. ")")
    must(save_control(rdir, st))
  elseif opts.ensure_discuss and interactive_ok then
    local has_discuss = st.discuss_block_id and st.discuss_block_id ~= "" and rexc.block_exists(st.discuss_block_id, st.session_id)
    if not has_discuss then
      local wrapped, discuss_cwd, tab_label, block_label, hpath = build_recovery_discuss_cmd(rdir, st)
      handoff_path = hpath
      local pane = must(rexc.spawn_pane{
        session_id = st.session_id,
        kind = "window",
        window_label = tab_label,
        label = block_label,
        focus = true,
        command = wrapped,
        cwd = discuss_cwd,
        keep_open = true,
      })
      st.discuss_block_id = pane.block_id
      st.discuss_window_id = pane.window_id
      reopened_discuss = true
      state.record_event(st, "discuss_reopened", "reopened closed Discuss pane in existing session")
      must(save_control(rdir, st))
    end
  end

  return {
    session_id = st.session_id,
    discuss_block_id = st.discuss_block_id,
    discuss_window_id = st.discuss_window_id,
    reopened_session = reopened_session,
    reopened_discuss = reopened_discuss,
    handoff_path = handoff_path,
  }
end

local function generate_plan_headless(rdir, st, out_plan_path)
  local spec_p = st.spec_path or util.join_path(rdir, "01-spec.md")
  if not util.file_exists(spec_p) then
    error("cannot generate plan: missing spec file at " .. tostring(spec_p), 0)
  end
  local prof = must(agent.resolve_profile(cfg, st, "plan", nil))
  local role_cfg = cfg.roles.plan or {}
  local schema_path = role_cfg.schema and util.join_path(repo_root, role_cfg.schema) or util.join_path(repo_root, "schemas", "plan.schema.json")
  local timeout_sec = role_cfg.timeout_seconds or 1200
  local tmp_out = util.join_path(rdir, "out-plan.txt")
  os.remove(tmp_out)

  local body = string.format(
    "Read the frozen specification at `%s` and inspect the repository at `%s`.\nDecompose the work into an acyclic task DAG matching the strict JSON schema (include affected existing test files in `owns`).",
    spec_p,
    tostring((st.cloned and st.clone_dir) or st.origin_repo or ".")
  )
  local full_prompt = agent.compose_prompt(cfg, "plan", body)
  local child_argv = must(agent.build_headless_cmd(cfg, prof, "plan", {
    cwd = (st.cloned and st.clone_dir) or st.origin_repo,
    add_dirs = { state.project_cache_dir(cfg, st.project), rdir },
    prompt = full_prompt,
    schema_path = schema_path,
    output_file = tmp_out,
    timeout_seconds = timeout_sec,
    access = "read-only",
  }))

  local r, rerr = rex.exec(child_argv, {
    cwd = (st.cloned and st.clone_dir) or st.origin_repo,
    timeout = timeout_sec,
  })
  if not r or not r.ok then
    error("headless plan generation failed: " .. util.trim((r and (r.stderr ~= "" and r.stderr or r.stdout)) or tostring(rerr)), 0)
  end

  local parsed = agent.parse_output(prof.tool, (r.stdout or "") .. "\n" .. (r.stderr or ""), tmp_out, nil)
  if parsed.ok == false then
    error("headless plan generation did not reach a valid terminal result: " .. tostring(parsed.error), 0)
  end
  local plan_obj = parsed.structured or util.extract_json(parsed.text or "")
  if type(plan_obj) ~= "table" or type(plan_obj.tasks) ~= "table" then
    error("headless plan did not return valid plan JSON", 0)
  end
  local valid, verrs = dag.validate_plan(plan_obj)
  if not valid then
    error("generated plan failed validation:\n- " .. table.concat(verrs, "\n- "), 0)
  end
  local target_path = out_plan_path or util.join_path(rdir, "02-plan.json")
  must(util.write_json(target_path, plan_obj, true, {
    arrays = {
      "tasks",
      "tasks.*.depends_on",
      "tasks.*.owns",
      "tasks.*.test_points",
    },
    nullable = {
      "tasks.*.complexity_reason",
      "tasks.*.profile",
    },
  }))
  return target_path, plan_obj
end

-- Execute a brand-new, zero-memory `plan_review` critic pass over `01-spec.md` + `02-plan.json` + origin repo,
-- auditing solution design, task decomposition/owns boundaries, and task `complexity` (coding model routing)
-- BEFORE human gives final approval to clone & dispatch workers!
local function run_plan_review_headless(rdir, st, plan_path, opts)
  opts = opts or {}
  local spec_p = st.spec_path or util.join_path(rdir, "01-spec.md")
  if not util.file_exists(spec_p) then
    error("cannot review plan: missing spec file at " .. tostring(spec_p), 0)
  end
  if not plan_path or not util.file_exists(plan_path) then
    error("cannot review plan: missing plan file at " .. tostring(plan_path), 0)
  end

  local count = sync_plan_into_state(rdir, st, plan_path)
  local pr_round = (tonumber(st.plan_review_round) or 0) + 1
  local pr_started_ep = os.time()
  st.plan_review_round = pr_round
  st.stage = "plan_review"
  st.waiting_role = nil
  state.clear_waiting(st)
  state.record_event(st, "plan_review_started", string.format("starting zero-memory plan & complexity review (r%d) over %d tasks", pr_round, count))
  must(save_control(rdir, st))

  local want_board = opts.open_board ~= false
    and (cfg.settings and cfg.settings.auto_open_board ~= false)
    and (cfg.settings and cfg.settings.auto_prompt_on_complete ~= false)
  if want_board then
    pcall(ensure_run_workspace_alive, rdir, st, { ensure_discuss = false })
    pcall(board.ensure_open, cfg, repo_root, rdir, st, {})
  end

  local role_cfg = cfg.roles.plan_review or {}
  local schema_path = role_cfg.schema and util.join_path(repo_root, role_cfg.schema)
    or util.join_path(repo_root, "schemas", "plan_review.schema.json")
  local timeout_sec = tonumber(role_cfg.timeout_seconds) or 1200
  local review_cwd = (st.cloned and st.clone_dir and util.file_exists(st.clone_dir)) and st.clone_dir or st.origin_repo

  local simple_prof = (st.overrides and st.overrides.code_simple) or (cfg.roles.code_simple and cfg.roles.code_simple.profile) or "codex_sol"
  local complex_prof = (st.overrides and st.overrides.code_complex) or (cfg.roles.code_complex and cfg.roles.code_complex.profile) or "agy_neon"
  local ps_cfg = cfg.profiles and cfg.profiles[simple_prof]
  local pc_cfg = cfg.profiles and cfg.profiles[complex_prof]
  local routing_note = string.format(
    "- `complexity = \"simple\"` -> `%s` (%s/%s)\n- `complexity = \"complex\"` -> `%s` (%s/%s)",
    simple_prof, tostring(ps_cfg and ps_cfg.tool or "-"), tostring(ps_cfg and ps_cfg.model or "-"),
    complex_prof, tostring(pc_cfg and pc_cfg.tool or "-"), tostring(pc_cfg and pc_cfg.model or "-")
  )

  local body = string.format(
    table.concat({
      "Conduct an independent, zero-memory pre-dispatch review before workers are dispatched.",
      "- Frozen Specification: `%s`",
      "- Task Decomposition Plan: `%s`",
      "- Repository Root (read-only): `%s`",
      "- Current Coding Model Routing by Task Complexity:\n%s",
      "Verify: (1) whether the technical plan accurately satisfies the spec & codebase reality, (2) whether task decomposition, `depends_on`, and `owns` (including affected `tests/` files) are sound and conflict-free, (3) whether every task's `complexity` (`simple` vs `complex`) properly matches the assigned coding model above, and (4) whether `test_points` and `accept_cmd` are tight and deterministic.",
      "Output strict JSON matching the plan_review schema.",
    }, "\n"),
    spec_p,
    plan_path,
    tostring(review_cwd or "."),
    routing_note
  )
  local full_prompt = agent.compose_prompt(cfg, "plan_review", body)

  local rev_obj, last_err, used_prof = nil, nil, nil
  local halted_on_quota = false
  local non_quota_attempts = 0
  local explicit_prof = opts.profile_name
  local allow_auto_fb = (cfg.settings and cfg.settings.auto_fallback_on_quota == true)

  local function format_quota_halt(p, retry_after)
    return string.format(
      "方案与拆解评审模型 '%s' (%s/%s%s) 额度不足已卡停%s（未自动降级模型或思考强度）；请向用户通报卡停，由用户决定切换备选模型或等待额度恢复",
      tostring(p.name),
      tostring(p.tool),
      tostring(p.model),
      p.effort and ("/" .. tostring(p.effort)) or "",
      retry_after and ("，预计恢复: " .. tostring(retry_after)) or ""
    )
  end

  for _ = 1, 4 do
    local prof, perr = agent.resolve_profile(cfg, st, "plan_review", nil, { profile_name = explicit_prof })
    explicit_prof = nil
    if not prof then
      last_err = perr
      if tostring(perr):find("quota", 1, true) or tostring(perr):find("exhausted", 1, true) then
        halted_on_quota = true
      end
      break
    end
    local q = agent.preflight_quota(cfg, prof)
    if not q.ok and q.exhausted then
      st.exhausted_profiles[prof.name] = { at = util.now_iso(), reason = q.reason }
      if allow_auto_fb then
        local fb = agent.next_fallback(cfg, st, "plan_review", prof.name)
        if fb then
          explicit_prof = fb
        else
          halted_on_quota = true
          last_err = format_quota_halt(prof, nil)
          break
        end
      else
        halted_on_quota = true
        last_err = format_quota_halt(prof, nil)
        break
      end
    else
      non_quota_attempts = non_quota_attempts + 1
      local meta_path = util.join_path(rdir, "meta-plan_review.json")
      local log_path = util.join_path(rdir, "logs", "plan_review.log")
      local out_file = util.join_path(rdir, "out-plan_review.txt")
      os.remove(meta_path)
      os.remove(out_file)

      local child_argv = must(agent.build_headless_cmd(cfg, prof, "plan_review", {
        cwd = review_cwd,
        add_dirs = { state.project_cache_dir(cfg, st.project), rdir },
        prompt = full_prompt,
        schema_path = schema_path,
        output_file = out_file,
        timeout_seconds = timeout_sec,
        access = "read-only",
        fresh_session = true,
      }))

      st.total_invocations = (st.total_invocations or 0) + 1
      local exit_ok = false
      local raw_log = ""

      if is_session_alive(st.session_id) then
        local pr_label = tostring(st.work) .. " : PR:plan_review"
        local show_pr_tab = util.contains((cfg.settings and cfg.settings.visible_worker_phases) or {}, "plan_review")
        local wrapped = agent.wrap_command(cfg, {
          role = "plan_review",
          task_id = "PR",
          title = pr_label,
          meta_path = meta_path,
          log_path = log_path,
          cwd = review_cwd,
          timeout_seconds = timeout_sec,
          interactive = false,
        }, child_argv)
        local pane, serr = rexc.spawn_pane{
          session_id = st.session_id,
          kind = show_pr_tab and "window" or "detached",
          window_label = pr_label,
          label = pr_label,
          focus = false,
          command = wrapped,
          cwd = review_cwd,
          keep_open = true,
        }
        if not pane then
          last_err = "failed to spawn plan_review pane: " .. tostring(serr)
          break
        end
        local step_start_ep = os.time()
        st.active_runs["PLAN_REVIEW"] = {
          run_key = "PLAN_REVIEW",
          role = "plan_review",
          phase = "plan_review",
          round = pr_round,
          profile_name = prof.name,
          tool = prof.tool,
          model = prof.model,
          block_id = pane.block_id,
          window_id = pane.window_id,
          detached = pane.detached,
          meta_path = meta_path,
          log_path = log_path,
          out_file = out_file,
          started_at = util.now_iso(),
          started_epoch = step_start_ep,
        }
        state.record_event(st, "dispatch", string.format("dispatched fresh zero-memory plan_review (%s/%s)", prof.tool, prof.model), { block_id = pane.block_id, round = pr_round })
        must(save_control(rdir, st))
        -- Resize/refresh the bottom Progress Board immediately so `PR` + `T1..Tn` + live spotlight are all visible!
        if want_board then
          pcall(board.ensure_open, cfg, repo_root, rdir, st, {})
        end

        local deadline = os.time() + timeout_sec + 15
        local meta = nil
        while os.time() <= deadline do
          if util.file_exists(meta_path) then
            meta = util.read_json(meta_path)
            if meta and meta.status and meta.status ~= "running" then break end
          elseif not rexc.block_exists(pane.block_id, st.session_id) then
            meta = { status = "interrupted", exit_code = 130 }
            break
          end
          if rex.sleep then rex.sleep(0.4) else rex.exec({ "sleep", "0.4" }) end
        end
        raw_log = util.read_file(log_path) or ""
        pcall(rexc.close_block, st.session_id, pane.block_id)
        local cur_st = state.load(rdir)
        if cur_st then st = cur_st end
        st.active_runs["PLAN_REVIEW"] = nil
        exit_ok = (meta ~= nil and tonumber(meta.exit_code) == 0 and not meta.timed_out and not meta.interrupted)
      else
        local r, rerr = rex.exec(child_argv, { cwd = review_cwd, timeout = timeout_sec })
        raw_log = ((r and r.stdout) or "") .. "\n" .. ((r and r.stderr) or tostring(rerr or ""))
        util.mkdir_p(util.dirname(log_path))
        util.atomic_write(log_path, raw_log)
        exit_ok = (r ~= nil and r.ok == true)
      end

      local is_quota, qpat, retry_after = agent.check_quota_text(cfg, prof.tool, raw_log)
      if not exit_ok and is_quota then
        st.exhausted_profiles[prof.name] = {
          at = util.now_iso(),
          reason = "matched quota pattern: " .. tostring(qpat),
          retry_after = retry_after,
        }
        if allow_auto_fb then
          local fb = agent.next_fallback(cfg, st, "plan_review", prof.name)
          if fb then
            state.record_event(st, "quota_fallback", string.format("plan_review hit quota on %s; switching -> %s", prof.name, fb))
            must(save_control(rdir, st))
            explicit_prof = fb
            non_quota_attempts = non_quota_attempts - 1
          else
            halted_on_quota = true
            last_err = format_quota_halt(prof, retry_after)
            break
          end
        else
          halted_on_quota = true
          last_err = format_quota_halt(prof, retry_after)
          break
        end
      elseif exit_ok then
        local parsed = agent.parse_output(prof.tool, raw_log, out_file, nil)
        local parsed_rev, perr2 = verify.parse_plan_review(parsed.structured or (parsed.text or ""))
        if parsed_rev then
          rev_obj = parsed_rev
          used_prof = prof
          break
        end
        last_err = perr2
        if non_quota_attempts >= 2 then break end
      else
        last_err = "plan_review failed: " .. util.trim(util.tail_text(raw_log, 600))
        if non_quota_attempts >= 2 then break end
      end
    end
  end

  local pr_dur = math.max(1, os.time() - pr_started_ep)
  st.last_plan_review_duration = pr_dur
  st.active_runs["PLAN_REVIEW"] = nil
  if not rev_obj then
    st.stage = "plan"
    st.waiting_role = "plan_review"
    local wkind = halted_on_quota and "quota" or "error"
    local wopts = halted_on_quota and { "fallback", "retry", "abort" } or { "retry", "abort" }
    state.set_waiting(st, wkind, tostring(last_err or "plan_review failed"), wopts, nil)
    handoff.append_live_feed(rdir, halted_on_quota and "plan_review_quota" or "plan_review_error", tostring(last_err or "plan_review failed"))
    must(save_control(rdir, st))
    if want_board then pcall(board.ensure_open, cfg, repo_root, rdir, st, {}) end
    pcall(handoff.notify_conductor_if_needed, cfg, rdir, st)
    error(tostring(last_err or "plan_review failed"), 0)
  end
  st.waiting_role = nil

  local json_out = util.join_path(rdir, "02-plan-review.json")
  local md_out = util.join_path(rdir, "02-plan-review.md")
  must(util.write_json(json_out, rev_obj, true))
  local md_body = verify.format_plan_review_markdown(rev_obj, cfg, st, used_prof)
  must(util.atomic_write(md_out, md_body))

  st.plan_review = {
    verdict = rev_obj.verdict,
    summary = rev_obj.summary,
    profile = used_prof.name,
    tool = used_prof.tool,
    model = used_prof.model,
    effort = used_prof.effort,
    fresh_session = true,
    round = pr_round,
    duration_seconds = pr_dur,
    reviewed_at = util.now_iso(),
    findings_count = #(rev_obj.findings or {}),
    complexity_mismatch_count = rev_obj.complexity_mismatch_count or 0,
    json_path = json_out,
    md_path = md_out,
  }
  st.stage = "plan_reviewed"
  local gate_msg = string.format(
    "独立评审已完成 (%s · 结论=%s · %d 条意见 · 难度异议 %d 项，报告: %s)，请结合评审与拆解方案决定是否同意开工",
    used_prof.name,
    rev_obj.verdict,
    #(rev_obj.findings or {}),
    rev_obj.complexity_mismatch_count or 0,
    md_out
  )
  state.set_waiting(st, "plan_approval", gate_msg, { "approve", "abort" }, nil)
  state.record_event(st, "plan_reviewed", gate_msg, {
    verdict = rev_obj.verdict,
    profile = used_prof.name,
    findings = #(rev_obj.findings or {}),
    complexity_mismatches = rev_obj.complexity_mismatch_count or 0,
  })
  handoff.append_live_feed(rdir, "plan_reviewed", gate_msg)
  must(save_control(rdir, st))
  if want_board then pcall(board.ensure_open, cfg, repo_root, rdir, st, {}) end

  if opts.notify_conductor == true then
    pcall(handoff.notify_conductor_if_needed, cfg, rdir, st)
  end

  return {
    ok = true,
    stage = st.stage,
    verdict = rev_obj.verdict,
    profile = used_prof.name,
    tool = used_prof.tool,
    model = used_prof.model,
    fresh_session = true,
    findings_count = #(rev_obj.findings or {}),
    complexity_mismatch_count = rev_obj.complexity_mismatch_count or 0,
    review_json_path = json_out,
    review_md_path = md_out,
    review = rev_obj,
  }
end

local function approve_and_materialize_clone(rdir, st, opts)
  opts = opts or {}
  if st.is_git == false then
    error("discussion-only run (non-git directory): initialize git first before dispatching tasks", 0)
  end
  if #(st.task_order or {}) == 0 then error("no tasks loaded", 0) end

  -- Validate approved_tasks (comma-separated string or array) STRICTLY BEFORE cloning or mutating state!
  local approved_set = nil
  if opts.approved_tasks ~= nil then
    local aset, aerr = dag.validate_approved_tasks(st, opts.approved_tasks)
    if not aset then
      error(aerr, 0)
    end
    approved_set = aset
  end

  if not st.cloned or not st.clone_dir or not util.file_exists(util.join_path(st.clone_dir, ".git")) then
    local pre = git.preflight(st.origin_repo, st.base_branch)
    if not pre.ok then
      local msgs = {}
      for _, iss in ipairs(pre.issues or {}) do msgs[#msgs + 1] = iss.message end
      if opts.strict_preflight == true and not opts.as_is then
        error("preflight blocked before cloning (pass as_is=true to proceed anyway): " .. table.concat(msgs, "; "), 0)
      end
      for _, m in ipairs(msgs) do
        st.warnings[#st.warnings + 1] = "preflight: " .. m
      end
    end
    local work_root = util.expand_home((cfg.settings and cfg.settings.work_root) or "~/aiw")
    local clone_dir = util.join_path(work_root, st.project, st.work)
    st.base_branch = pre.base_branch
    st.branch = st.branch or ("aiw/" .. st.work)
    must(git.clone_local(st.origin_repo, clone_dir, st.base_branch, st.branch))
    st.clone_dir = clone_dir
    st.cloned = true
    state.record_event(st, "cloned", "cloned origin into " .. clone_dir .. " on branch " .. st.branch)
  end

  if approved_set then
    for _, tid in ipairs(st.task_order) do
      if not approved_set[tid] and st.tasks[tid].status == "pending" then
        st.tasks[tid].status = "skipped"
      end
    end
  end

  local to_commit = {}
  if st.spec_path and util.file_exists(st.spec_path) then
    if util.starts_with(st.spec_path, st.clone_dir) then
      to_commit[#to_commit + 1] = st.spec_path:sub(#st.clone_dir + 2)
    else
      local rel_spec = util.join_path(st.docs_dir or ("docs/" .. st.work), "01-spec.md")
      local dst_spec = util.join_path(st.clone_dir, rel_spec)
      local raw_spec = util.read_file(st.spec_path)
      if raw_spec then
        util.atomic_write(dst_spec, raw_spec)
        st.spec_path = dst_spec
        to_commit[#to_commit + 1] = rel_spec
      end
    end
  end
  if st.plan_path and util.file_exists(st.plan_path) then
    if util.starts_with(st.plan_path, st.clone_dir) then
      to_commit[#to_commit + 1] = st.plan_path:sub(#st.clone_dir + 2)
    else
      local rel_plan = util.join_path(st.docs_dir or ("docs/" .. st.work), "02-plan.json")
      local dst_plan = util.join_path(st.clone_dir, rel_plan)
      local raw_plan = util.read_file(st.plan_path)
      if raw_plan then
        util.atomic_write(dst_plan, raw_plan)
        st.plan_path = dst_plan
        to_commit[#to_commit + 1] = rel_plan
      end
    end
  end
  local cache_rev_md = (st.plan_review and st.plan_review.md_path) or util.join_path(rdir, "02-plan-review.md")
  if cache_rev_md and util.file_exists(cache_rev_md) then
    if util.starts_with(cache_rev_md, st.clone_dir) then
      to_commit[#to_commit + 1] = cache_rev_md:sub(#st.clone_dir + 2)
    else
      local rel_rev = util.join_path(st.docs_dir or ("docs/" .. st.work), "02-plan-review.md")
      local dst_rev = util.join_path(st.clone_dir, rel_rev)
      local raw_rev = util.read_file(cache_rev_md)
      if raw_rev then
        util.atomic_write(dst_rev, raw_rev)
        to_commit[#to_commit + 1] = rel_rev
      end
    end
  end
  if #to_commit > 0 then
    git.commit_files_in_clone(st.clone_dir, to_commit, "docs: freeze spec and plan")
  end
  st.stage = "dispatch"
  state.clear_waiting(st)
  state.record_event(st, "plan_approved", "plan approved; ready for dispatch")
  must(save_control(rdir, st))

  local board_res = nil
  if opts.open_board ~= false
    and (cfg.settings and cfg.settings.auto_open_board ~= false)
    and (cfg.settings and cfg.settings.auto_prompt_on_complete ~= false)
  then
    pcall(ensure_run_workspace_alive, rdir, st, { ensure_discuss = true })
    local ok_b, bres = pcall(board.ensure_open, cfg, repo_root, rdir, st, { restart = true })
    if ok_b then board_res = bres end
  end
  return board_res
end

if cmd == "help" then
  return {
    commands = {
      "new          (repo, work, goal?, as_is?, discuss_profile?, base_branch?, reuse_discuss?)",
      "list         (include_done?)",
      "status       (run_dir)",
      "reopen       (run_dir, focus?)",
      "board        (run_dir, open?, once?, interval?, block_id?)",
      "plan         (run_dir, plan_path?)",
      "load-plan    (run_dir, plan_path)",
      "review-plan  (run_dir, plan_path?, profile?, notify_conductor?)",
      "approve-plan (run_dir, approved_tasks?, skip_plan_review?)",
      "start        (run_dir, plan_path?, approved_tasks?, start_daemon?, skip_plan_review?)",
      "ready        (run_dir)",
      "override     (run_dir, role, profile, reopen_discuss?)",
      "cr           (run_dir, reason, impacted?)",
      "resolve      (run_dir, action=retry|accept|escalate|fallback|skip|unfreeze|extend_budget|pause_conductor|resume_conductor|abort, profile?, task_id?)",
      "push-back    (run_dir, skip_prompt?)",
      "cleanup      (run_dir, mode=all|clone, force?)",
      "discard      (run_dir, close_session?)",
      "daemon       (run_dir)",
      "reconcile    (run_dir)",
      "models       ()",
    },
  }

elseif cmd == "models" then
  return { profiles = cfg.profiles, roles = cfg.roles, settings = cfg.settings }

elseif cmd == "list" then
  local include_done = (args.include_done == true or args.include_done == "true" or args.all == true or args.all == "true")
  local runs = state.list_runs(cfg, {
    include_v1 = args.include_v1 == true,
    active_only = not include_done,
  })
  local out = {}
  for _, e in ipairs(runs) do
    out[#out + 1] = {
      run_id = e.state.run_id,
      run_dir = e.rdir,
      stage = e.state.stage,
      branch = e.state.branch,
      waiting_human = e.state.waiting_human,
      waiting_kind = e.state.waiting_kind,
      waiting_reason = e.state.waiting_reason,
      freeze_dispatch = e.state.freeze_dispatch,
    }
  end
  return { runs = out }

elseif cmd == "new" then
  local repo_raw = args.repo or "__empty__"
  local work_input = must(args.work, "missing work name")
  local work = util.slugify(work_input)
  if work == "" then
    error("invalid work name '" .. tostring(work_input) .. "': must include letters, numbers, or Chinese/Unicode characters", 0)
  end
  local goal = args.goal or ""
  local repo
  local project
  if repo_raw == "__empty__" or util.trim(repo_raw) == "" then
    local cache_root = util.expand_home((cfg.settings and cfg.settings.cache_root) or "~/.aiworkflow")
    repo = util.join_path(cache_root, "_scratch", work)
    must(util.mkdir_p(repo))
    project = "_scratch"
  else
    repo = util.normalize_path(util.expand_home(util.trim(repo_raw)))
    local dir_chk = rex.exec({ "test", "-d", repo })
    if not dir_chk or not dir_chk.ok then
      if args.create_dir then
        must(util.mkdir_p(repo))
      else
        error("directory does not exist: " .. repo .. " (pass create_dir=true to create it)", 0)
      end
    end
    project = util.basename(repo)
  end
  local pcfg = config.load_project_config(cfg, project)
  local base_hint = args.base_branch or (pcfg and pcfg.base_branch)

  local pre = git.preflight(repo, base_hint)
  local is_git = (pre.reason ~= "no_git")

  local rdir = state.run_dir(cfg, project, work)
  must(util.mkdir_p(rdir))
  local docs_dir = (pcfg and pcfg.docs_dir) or ("docs/" .. work)
  local origin_repo = is_git and pre.repo_root or repo
  local branch = is_git and (args.branch or ("aiw/" .. work)) or nil
  local base_branch = is_git and pre.base_branch or nil
  -- Deferred clone: discuss directly inside the ORIGINAL directory (zero new-repo trust dialog,
  -- zero premature clone, zero untracked files in origin). Cloning happens on `approve-plan`.
  local discuss_cwd = origin_repo
  local spec_path = util.join_path(rdir, "01-spec.md")

  if not util.file_exists(spec_path) then
    local spec_tpl = string.format(
      "# %s — Specification (v1)%s\n\n## Goal\n%s\n\n## Scope\n- TBD during discussion\n\n## Out of Scope\n- TBD\n\n## Acceptance Criteria\n- TBD\n",
      work, is_git and "" or " (Discussion Only)", goal ~= "" and goal or "TBD"
    )
    must(util.atomic_write(spec_path, spec_tpl))
  end

  local workspace_label = work .. " · " .. project
  local discuss_label = work .. " : Discuss"
  local discuss_block_label = work .. " : discuss"

  local sess
  local session_id
  local discuss_block_id
  local discuss_window_id
  local session_mode = args.session_mode or (cfg.settings and cfg.settings.session_mode) or "new"
  local reuse_discuss = (args.reuse_discuss == true or args.reuse_discuss == "true")
  local inherited_overrides = nil
  local focus_result = nil

  if reuse_discuss then
    session_id = args.session_id or args.caller_session_id or rex.session_id
    if not session_id or session_id == "" then
      error("reuse_discuss=true requires an active Rex session (run inside Discuss or pass session_id=...)", 0)
    end
    local bl = rexc.list_blocks(session_id) or {}
    local candidate_bid = args.discuss_block_id or os.getenv("REX_BLOCK")
    for _, b in ipairs(bl) do
      if candidate_bid and b.block_id == candidate_bid then
        discuss_block_id = b.block_id
        discuss_window_id = b.window_id
        break
      end
    end
    if not discuss_block_id then
      for _, b in ipairs(bl) do
        local low = tostring(b.label or ""):lower()
        if util.ends_with(low, " : discuss") or util.ends_with(low, ":discuss") then
          discuss_block_id = b.block_id
          discuss_window_id = b.window_id
          break
        end
      end
    end
    -- Inherit conductor profile override from the previous run in THIS Discuss pane unless explicitly overridden,
    -- and retire any unstarted pure-discussion stub (`stage == "discuss"`, `cloned == false`, 0 tasks) superseded in the same Discuss pane.
    local norm_new_rdir = util.normalize_path(rdir)
    local prev_epoch = -1
    for _, entry in ipairs(state.list_runs(cfg)) do
      local ost = entry.state
      local ordir = entry.rdir and util.normalize_path(entry.rdir) or ""
      if ost and ordir ~= norm_new_rdir and ost.session_id == session_id then
        local same_pane = (discuss_block_id == nil) or (ost.discuss_block_id == nil) or (ost.discuss_block_id == discuss_block_id)
        if same_pane then
          if not args.discuss_profile and (tonumber(ost.created_epoch) or 0) >= prev_epoch then
            prev_epoch = tonumber(ost.created_epoch) or 0
            if type(ost.overrides) == "table" and ost.overrides.discuss then
              inherited_overrides = {}
              for _, crole in ipairs(handoff.CONDUCTOR_ROLES) do
                if ost.overrides[crole] then
                  inherited_overrides[crole] = ost.overrides[crole]
                end
              end
            end
          end
          if ost.stage == "discuss" and ost.cloned ~= true and #(ost.task_order or {}) == 0 then
            ost.stage = "done"
            state.clear_waiting(ost)
            state.record_event(ost, "superseded", "discussion superseded by " .. tostring(project) .. "/" .. tostring(work))
            pcall(save_control, entry.rdir, ost)
          end
        end
      end
    end
  elseif not args.skip_discuss then
    local tmp_st = {
      overrides = args.discuss_profile and { discuss = args.discuss_profile } or {},
      exhausted_profiles = {},
    }
    local prof = must(agent.resolve_profile(cfg, tmp_st, "discuss", nil))
    local mode_note = is_git
      and ("模式：原目录讨论（勿改代码；plan 审批后 clone 至 ~/aiw/" .. project .. "/" .. work .. "，分支 " .. branch .. "）")
      or "模式：纯需求讨论（非 git，无 clone/代码改动）"
    local parts = {
      mode_note,
      "Spec: " .. spec_path,
      "Run dir: " .. rdir,
    }
    if goal ~= "" then
      parts[#parts + 1] = "目标: " .. goal
    end
    local init_prompt = agent.compose_prompt(cfg, "discuss", table.concat(parts, "\n"))
    local argv = must(agent.build_interactive_cmd(prof, {
      cwd = discuss_cwd,
      add_dirs = { state.project_cache_dir(cfg, project), rdir },
      prompt = init_prompt,
    }))
    local wrapped = agent.wrap_command(cfg, {
      role = "discuss",
      title = discuss_label,
      cwd = discuss_cwd,
      interactive = true,
    }, argv)

    if session_mode == "current" and (args.caller_session_id or rex.session_id) then
      session_id = args.caller_session_id or rex.session_id
      local pane = must(rexc.spawn_pane{
        session_id = session_id,
        kind = "window",
        window_label = discuss_label,
        label = discuss_block_label,
        focus = true,
        command = wrapped,
        cwd = discuss_cwd,
        keep_open = true,
      })
      discuss_block_id = pane.block_id
      discuss_window_id = pane.window_id
      focus_result = rexc.focus_session_on_clients(session_id, discuss_window_id)
    else
      -- Dedicated workspace (<work> · <project>) opening directly into ONE clean <work>:Discuss tab
      sess = must(rexc.create_session(workspace_label, discuss_cwd, discuss_label, {
        command = wrapped,
        keep_open = true,
      }))
      session_id = sess.session_id
      discuss_window_id = sess.initial_windows and sess.initial_windows[1] and sess.initial_windows[1].window_id or nil
      discuss_block_id = sess.initial_windows and sess.initial_windows[1] and sess.initial_windows[1].block_ids and sess.initial_windows[1].block_ids[1] or nil
      if discuss_block_id then
        pcall(function()
          rexc.ensure_attached(session_id)
          rex.session.set_block_label{ session_id = session_id, block_id = discuss_block_id, label = discuss_block_label }
        end)
      end
      -- Auto-jump connected Rex apps (Mac mini / MacBook Air) straight to the new workspace/tab
      focus_result = rexc.focus_session_on_clients(session_id, discuss_window_id)
    end
  else
    sess = rexc.create_session(workspace_label, discuss_cwd, work .. ":Main")
    session_id = sess and sess.session_id or rex.session_id
  end

  local st = state.new_state{
    project = project,
    work = work,
    host = args.host or (cfg.settings and cfg.settings.default_host) or "local",
    origin_repo = origin_repo,
    clone_dir = nil,
    cloned = false,
    is_git = is_git,
    base_branch = base_branch,
    branch = branch,
    docs_dir = docs_dir,
    spec_path = spec_path,
    session_id = session_id,
    discuss_block_id = discuss_block_id,
    discuss_window_id = discuss_window_id,
  }
  if inherited_overrides then
    for k, v in pairs(inherited_overrides) do
      st.overrides[k] = v
    end
  end
  if args.discuss_profile then
    for _, crole in ipairs(handoff.CONDUCTOR_ROLES) do
      st.overrides[crole] = args.discuss_profile
    end
  end
  st.stage = "discuss"
  state.record_event(
    st,
    "created",
    reuse_discuss
      and ("initialized " .. work .. " reusing active Discuss pane in origin " .. origin_repo .. " (clone deferred until approve-plan)")
      or (is_git and ("initialized discuss in origin " .. origin_repo .. " (clone deferred until approve-plan)") or ("initialized discussion-only run (non-git) at " .. origin_repo)),
    { cloned = false, is_git = is_git, reused_discuss = reuse_discuss }
  )
  must(state.save(rdir, st))

  local board_res = nil
  if (reuse_discuss or not args.skip_discuss)
    and args.open_board ~= false
    and (cfg.settings and cfg.settings.auto_open_board ~= false)
    and (cfg.settings and cfg.settings.auto_prompt_on_complete ~= false)
  then
    local ok_b, bres = pcall(board.ensure_open, cfg, repo_root, rdir, st, { restart = true })
    if ok_b then board_res = bres end
  end

  return {
    run_id = st.run_id,
    run_dir = rdir,
    origin_repo = origin_repo,
    clone_dir = nil,
    cloned = false,
    is_git = is_git,
    branch = branch,
    spec_path = spec_path,
    session_id = session_id,
    workspace_label = workspace_label,
    discuss_block_id = discuss_block_id,
    board_block_id = board_res and board_res.block_id or nil,
    focus = focus_result,
  }

elseif cmd == "status" then
  local rdir = resolve_run_dir()
  local st = must(state.load(rdir))
  return { formatted = state.format_status(st), state = st }

elseif cmd == "plan" then
  local rdir = resolve_run_dir()
  local st = must(state.load(rdir))
  local out_path = args.plan_path or util.join_path(rdir, "02-plan.json")
  local generated_path = generate_plan_headless(rdir, st, out_path)
  local count = sync_plan_into_state(rdir, st, generated_path)
  state.record_event(st, "plan_generated", string.format("generated & loaded %d tasks into %s", count, generated_path))
  must(save_control(rdir, st))
  return { ok = true, plan_path = generated_path, task_count = count, task_order = st.task_order }

elseif cmd == "load-plan" then
  local rdir = resolve_run_dir()
  local st = must(state.load(rdir))
  local plan_path = must(args.plan_path, "missing plan_path")
  local count = sync_plan_into_state(rdir, st, plan_path)
  state.record_event(st, "plan_loaded", string.format("loaded %d tasks from %s", count, plan_path))
  must(save_control(rdir, st))
  return { ok = true, task_count = count, task_order = st.task_order }

elseif cmd == "review-plan" or cmd == "plan-review" then
  local rdir = resolve_run_dir()
  local st = must(state.load(rdir))
  local c1 = args.plan_path or util.join_path(rdir, "02-plan.json")
  local c2 = util.join_path(rdir, "plan.json")
  local found = util.file_exists(c1) and c1 or (util.file_exists(c2) and c2 or nil)
  if not found then
    found = generate_plan_headless(rdir, st, util.join_path(rdir, "02-plan.json"))
  end
  return run_plan_review_headless(rdir, st, found, {
    profile_name = args.profile,
    notify_conductor = (args.notify_conductor == true or args.notify_conductor == "true"),
    open_board = args.open_board,
  })

elseif cmd == "approve-plan" then
  local rdir = resolve_run_dir()
  local st = must(state.load(rdir))
  local c1 = args.plan_path or util.join_path(rdir, "02-plan.json")
  local c2 = util.join_path(rdir, "plan.json")
  local found = util.file_exists(c1) and c1 or (util.file_exists(c2) and c2 or nil)
  if found and not st.cloned then
    sync_plan_into_state(rdir, st, found)
  end
  if (args.require_plan_review == true or args.require_plan_review == "true")
    and not (args.skip_plan_review == true or args.skip_plan_review == "true")
    and type(st.plan_review) ~= "table"
  then
    error("plan review required before dispatch: run 'wf review-plan run_dir=" .. rdir .. "' first", 0)
  end
  local board_res = approve_and_materialize_clone(rdir, st, args)
  return {
    ok = true,
    stage = st.stage,
    clone_dir = st.clone_dir,
    branch = st.branch,
    board_block_id = board_res and board_res.block_id or nil,
    ready = dag.ready_tasks(st, cfg),
  }

elseif cmd == "start" then
  -- Launcher after human approves the reviewed plan:
  -- enforces `require_plan_review` by default (unless `skip_plan_review=true`), re-syncs latest `02-plan.json`,
  -- clones repo, commits frozen spec+plan+plan_review, opens Progress Board split, and starts background wf_daemon!
  local rdir = resolve_run_dir()
  local st = must(state.load(rdir))
  local skip_rev = (args.skip_plan_review == true or args.skip_plan_review == "true")
  if (cfg.settings and cfg.settings.require_plan_review ~= false)
    and not skip_rev
    and type(st.plan_review) ~= "table"
  then
    error(
      "plan review required before dispatch: run 'wf review-plan run_dir=" .. rdir .. "' first, present 02-plan-review.md + 02-plan.json to the user, and wait for user's final approval before running 'wf start'",
      0
    )
  end
  local c1 = args.plan_path or util.join_path(rdir, "02-plan.json")
  local c2 = util.join_path(rdir, "plan.json")
  local found = util.file_exists(c1) and c1 or (util.file_exists(c2) and c2 or nil)
  if not found and #(st.task_order or {}) == 0 then
    found = generate_plan_headless(rdir, st, util.join_path(rdir, "02-plan.json"))
  end
  if found and not st.cloned then
    local cnt = sync_plan_into_state(rdir, st, found)
    state.record_event(st, "plan_loaded", string.format("loaded %d tasks from %s", cnt, found))
  end
  local board_res = approve_and_materialize_clone(rdir, st, args)
  local daemon_res = nil
  if args.start_daemon ~= false then
    daemon_res = handoff.ensure_daemon_alive(repo_root, rdir, st)
  end
  return {
    ok = true,
    stage = st.stage,
    clone_dir = st.clone_dir,
    branch = st.branch,
    task_order = st.task_order,
    board_block_id = board_res and board_res.block_id or nil,
    daemon = daemon_res,
  }

elseif cmd == "ready" then
  local rdir = resolve_run_dir()
  local st = must(state.load(rdir))
  return { ready = dag.ready_tasks(st, cfg), freeze_dispatch = st.freeze_dispatch }

elseif cmd == "override" then
  local rdir = resolve_run_dir()
  local st = must(state.load(rdir))
  local role = must(args.role, "missing role")
  local profile = must(args.profile, "missing profile")
  local is_arbiter = agent.is_arbiter_switch(role) and args.single_role ~= true
  if role ~= "conductor" and not is_arbiter and not cfg.roles[role] then error("unknown role: " .. role, 0) end
  if not cfg.profiles[profile] then error("unknown profile: " .. profile, 0) end

  local is_conductor = handoff.is_conductor_switch(role, args.single_role == true)
  local force_unlock = (args.force == true or args.force == "true")
  if st.conductor_paused and not force_unlock and (is_conductor or handoff.is_conductor_subrole(role)) then
    error(
      string.format(
        "conductor '%s' is paused waiting for quota recovery (switching is locked to prevent incomplete handover); wait for quota reset and choose 'Resume Conductor'",
        tostring(st.conductor_profile_locked or st.overrides.discuss or "conductor")
      ),
      0
    )
  end
  if st.conductor_paused and force_unlock and (is_conductor or handoff.is_conductor_subrole(role)) then
    st.conductor_paused = false
    st.conductor_profile_locked = nil
    if st.waiting_kind == "conductor_quota" then
      st.waiting_kind = "paused"
    end
  end
  local old_conductor_profile = st.overrides.discuss or (cfg.roles.discuss and cfg.roles.discuss.profile) or "default"

  if is_conductor then
    -- Cascade across ALL conductor responsibilities so zero duties stay stuck on the old model!
    for _, crole in ipairs(handoff.CONDUCTOR_ROLES) do
      st.overrides[crole] = profile
    end
  elseif is_arbiter then
    -- Cascade across BOTH `独立总审` responsibilities (Task 1: plan_review + Task 2: review_arbiter)!
    for _, arole in ipairs(agent.ARBITER_ROLES) do
      st.overrides[arole] = profile
    end
  else
    st.overrides[role] = profile
  end
  st.exhausted_profiles[profile] = nil

  -- Preempt any in-flight headless calls owned by the OLD conductor (triage / summary / plan)
  -- so wf_daemon immediately re-runs them under the NEW conductor without penalty.
  -- In-flight worker calls (code_* / review) keep running undisturbed and route their results to the new conductor!
  local preempted_runs = {}
  if is_conductor then
    for rkey, rec in pairs(st.active_runs or {}) do
      if handoff.is_conductor_subrole(rec.role) and rec.profile_name ~= profile then
        rec.preempted_by_conductor_switch = true
        preempted_runs[#preempted_runs + 1] = rkey
        if rec.block_id then
          pcall(rexc.close_block, st.session_id, rec.block_id)
        end
      end
    end
  end

  state.record_event(
    st,
    "override",
    is_conductor
      and string.format("conductor handover (%s -> %s) across discuss/plan/triage/summary", tostring(old_conductor_profile), profile)
      or (is_arbiter
        and string.format("arbiter (独立总审) -> %s across plan_review/review_arbiter", profile)
        or string.format("role %s -> %s", role, profile)),
    { preempted = preempted_runs }
  )

  local new_discuss_block_id = nil
  local new_discuss_window_id = nil
  local closed_old_blocks = {}
  local handoff_bundle = nil
  local daemon_check = nil

  if is_conductor and args.reopen_discuss ~= false then
    local session_alive = false
    if st.session_id and st.session_id ~= "" then
      local sres = rexc.list_sessions()
      for _, s in ipairs((sres and sres.sessions) or {}) do
        if s.session_id == st.session_id then session_alive = true; break end
      end
    end

    -- 1. Collect old Discuss block(s) and capture their full conversation scrollback BEFORE closing!
    local old_blocks = {}
    local old_window_id = st.discuss_window_id
    local seen_old = {}
    if session_alive then
      if st.discuss_block_id and st.discuss_block_id ~= "" and rexc.block_exists(st.discuss_block_id, st.session_id) then
        old_blocks[#old_blocks + 1] = st.discuss_block_id
        seen_old[st.discuss_block_id] = true
      end
      local bl = rexc.list_blocks(st.session_id) or {}
      local prefix1 = tostring(st.work) .. " : discuss"
      local prefix2 = tostring(st.work) .. ":discuss"
      for _, b in ipairs(bl) do
        local lbl = tostring(b.label or "")
        if b.block_id and not seen_old[b.block_id] and (
          util.starts_with(lbl, prefix1) or util.starts_with(lbl, prefix2) or lbl == "WF:discuss"
        ) then
          old_blocks[#old_blocks + 1] = b.block_id
          seen_old[b.block_id] = true
          if not old_window_id and b.window_id then old_window_id = b.window_id end
        end
      end
    end

    -- 2. Build complete handover bundle (conversation transcript + docs + active workers + task artifacts)
    handoff_bundle = handoff.capture_and_build_bundle(cfg, rdir, st, old_conductor_profile, profile, old_blocks)

    local ts_now = os.time()
    local ack_path = util.join_path(handoff.handoff_dir(rdir), string.format("ack-%d-%s.ok", ts_now, profile))
    local new_meta_path = util.join_path(handoff.handoff_dir(rdir), string.format("new-discuss-%d.meta.json", ts_now))
    os.remove(ack_path)
    os.remove(new_meta_path)

    local prof = must(agent.resolve_profile(cfg, st, "discuss", nil, { profile_name = profile }))
    local discuss_cwd = (st.cloned and st.clone_dir) or st.origin_repo
    local mode_note = (st.is_git ~= false)
      and ((st.cloned and st.clone_dir)
        and ("模式：已在本地 clone `" .. st.clone_dir .. "`（分支 " .. tostring(st.branch) .. "，stage=" .. tostring(st.stage) .. "）")
        or ("模式：原目录讨论（勿改代码；plan 审批后 clone 至 ~/aiw/" .. st.project .. "/" .. st.work .. "，分支 " .. tostring(st.branch) .. "）"))
      or "模式：纯需求讨论（非 git，无 clone/代码改动）"
    local takeover_note = handoff_bundle.has_active_work
      and "你已正式接手正在执行的任务指挥权（含在跑任务完成后的 triage 裁决、summary 汇总与异常反馈处理）。先完整阅读交接包与实时反馈流，确认无误后立即写入「交接确认文件」（写入后系统才会关闭旧指挥窗口），再向用户简报当前进展。"
      or "你已接手上一任指挥的全部对话记忆与文档。先完整阅读交接包与 Spec，确认掌握上下文后立即写入「交接确认文件」（写入后系统才会关闭旧指挥窗口），再无缝继续讨论（勿让用户重复已聊过的内容）。"

    local init_prompt = agent.compose_prompt(cfg, "discuss", table.concat({
      mode_note,
      "交接包: " .. handoff_bundle.handoff_path,
      "交接确认文件: " .. ack_path,
      "实时反馈流: " .. handoff_bundle.live_feed_path,
      "Spec: " .. tostring(st.spec_path),
      "Run dir: " .. rdir,
      takeover_note,
    }, "\n"))
    local argv = must(agent.build_interactive_cmd(prof, {
      cwd = discuss_cwd,
      add_dirs = { state.project_cache_dir(cfg, st.project), rdir },
      prompt = init_prompt,
    }))
    local tab_label = st.work .. " : Discuss"
    local block_label = st.work .. " : discuss"
    local wrapped = agent.wrap_command(cfg, {
      role = "discuss",
      title = tab_label,
      meta_path = new_meta_path,
      cwd = discuss_cwd,
      interactive = true,
    }, argv)

    if session_alive then
      -- Mark old Discuss tab(s) as standby until the new conductor writes ack_path!
      for _, obid in ipairs(old_blocks) do
        pcall(function()
          rexc.ensure_attached(st.session_id)
          rex.session.set_block_label{ session_id = st.session_id, block_id = obid, label = st.work .. " : discuss:old" }
        end)
      end
      if old_window_id then
        pcall(function()
          rexc.ensure_attached(st.session_id)
          rex.session.set_window_label{ session_id = st.session_id, window_id = old_window_id, label = st.work .. " : Discuss (待交接确认)" }
        end)
      end

      local pane = must(rexc.spawn_pane{
        session_id = st.session_id,
        kind = "window",
        window_label = tab_label,
        label = block_label,
        focus = true,
        command = wrapped,
        cwd = discuss_cwd,
        keep_open = true,
      })
      new_discuss_window_id = pane.window_id
      new_discuss_block_id = pane.block_id

      -- DO NOT close old_blocks yet! Record pending_handover and wait for new conductor's ACK!
      if #old_blocks > 0 then
        st.pending_handover = {
          ack_path = ack_path,
          meta_path = new_meta_path,
          old_profile = old_conductor_profile,
          new_profile = profile,
          old_blocks = old_blocks,
          old_window_id = old_window_id,
          new_block_id = new_discuss_block_id,
          new_window_id = new_discuss_window_id,
          started_epoch = ts_now,
          timeout_seconds = tonumber(args.handover_timeout) or 180,
        }
      end
    else
      local ws_label = st.work .. " · " .. st.project
      local sess = must(rexc.create_session(ws_label, discuss_cwd, tab_label, {
        command = wrapped,
        keep_open = true,
      }))
      st.session_id = sess.session_id
      new_discuss_window_id = sess.initial_windows and sess.initial_windows[1] and sess.initial_windows[1].window_id or nil
      new_discuss_block_id = sess.initial_windows and sess.initial_windows[1] and sess.initial_windows[1].block_ids and sess.initial_windows[1].block_ids[1] or nil
      if new_discuss_block_id then
        pcall(function()
          rexc.ensure_attached(st.session_id)
          rex.session.set_block_label{ session_id = st.session_id, block_id = new_discuss_block_id, label = block_label }
        end)
      end
    end

    st.discuss_block_id = new_discuss_block_id
    st.discuss_window_id = new_discuss_window_id
    -- Make sure wf_daemon is alive on the LIVE `st.session_id` if tasks are actively running and not frozen/paused
    if args.ensure_daemon ~= false and not st.freeze_dispatch and not st.conductor_paused then
      daemon_check = handoff.ensure_daemon_alive(repo_root, rdir, st)
    end
    if new_discuss_block_id
      and args.open_board ~= false
      and (board.find_live_board_block(rdir, st) ~= nil or (
        (cfg.settings and cfg.settings.auto_open_board ~= false)
        and (cfg.settings and cfg.settings.auto_prompt_on_complete ~= false)
      ))
    then
      pcall(board.ensure_open, cfg, repo_root, rdir, st, { relocate = true })
    end
    if args.focus_clients ~= false and (cfg.settings and cfg.settings.auto_prompt_on_complete ~= false) then
      pcall(rexc.focus_session_on_clients, st.session_id, new_discuss_window_id)
    end
  end

  must(save_control(rdir, st))
  if st.pending_handover and args.spawn_watcher ~= false then
    pcall(handoff.spawn_handover_watcher, repo_root, rdir)
  end
  return {
    ok = true,
    is_conductor_handover = is_conductor,
    overrides = st.overrides,
    preempted_runs = preempted_runs,
    handoff_path = handoff_bundle and handoff_bundle.handoff_path or nil,
    ack_path = st.pending_handover and st.pending_handover.ack_path or nil,
    pending_handover = st.pending_handover ~= nil,
    live_feed_path = handoff_bundle and handoff_bundle.live_feed_path or nil,
    daemon_status = daemon_check,
    discuss_block_id = new_discuss_block_id,
    closed_old_blocks = closed_old_blocks,
  }

elseif cmd == "wait-handover" then
  local rdir = resolve_run_dir()
  local max_iters = tonumber(args.max_iters) or 400 -- ~200s at 0.5s intervals
  for _ = 1, max_iters do
    local st = state.load(rdir)
    if not st or not st.pending_handover then
      return { ok = true, status = "done" }
    end
    local res = handoff.reconcile_pending_handover(rdir, st)
    if res.status == "confirmed" or res.status == "rolled_back" or res.status == "timeout" or res.status == "none" then
      return { ok = true, result = res }
    end
    if rex.sleep then rex.sleep(0.5) else rex.exec({ "sleep", "0.5" }) end
  end
  return { ok = true, status = "max_iters" }

elseif cmd == "cr" then
  local rdir = resolve_run_dir()
  local st = must(state.load(rdir))
  local raw_reason = must(args.reason, "missing reason")
  local reason = util.trim(tostring(raw_reason):gsub("[\r\n]+", " "):gsub("[ \t]+", " "))
  if reason == "" then
    error("missing reason", 0)
  end
  local impacted = {}
  if type(args.impacted) == "string" and args.impacted ~= "" then
    for id in args.impacted:gmatch("[^,%s]+") do impacted[#impacted + 1] = id end
  elseif type(args.impacted) == "table" then
    impacted = args.impacted
  end
  local impact = dag.classify_cr_impact(st, impacted)
  local cr_num = #(st.changes or {}) + 1
  local cr_id = string.format("CR-%03d", cr_num)
  local cr_rel = util.join_path(st.docs_dir or ("docs/" .. st.work), "changes", cr_id .. ".md")
  local cr_abs = (st.cloned and st.clone_dir) and util.join_path(st.clone_dir, cr_rel) or util.join_path(rdir, "changes", cr_id .. ".md")
  local function fmt_cr_list(list)
    if type(list) ~= "table" or #list == 0 then return "无" end
    return table.concat(list, ", ")
  end
  local md = util.strip_trailing_whitespace(string.format(
    "# %s\n\n- Date: %s\n- Previous spec version: v%d\n- Reason: %s\n- Completed affected (create follow-up task): %s\n- Active affected (choose wait vs abort): %s\n- Pending affected (update brief before dispatch): %s\n- Transitive downstream: %s\n",
    cr_id, util.now_iso(), st.spec_version or 1, reason,
    fmt_cr_list(impact.completed_affected),
    fmt_cr_list(impact.active_affected),
    fmt_cr_list(impact.pending_affected),
    fmt_cr_list(impact.downstream)
  ))
  must(util.atomic_write(cr_abs, md))
  st.spec_version = (st.spec_version or 1) + 1
  st.freeze_dispatch = true
  st.freeze_reason = cr_id .. ": " .. reason
  clear_pending_push_on_control_change(st)
  st.changes[#st.changes + 1] = {
    id = cr_id,
    path = cr_abs,
    reason = reason,
    impact = impact,
    created_at = util.now_iso(),
  }
  state.set_waiting(st, "spec_change", st.freeze_reason, { "unfreeze", "abort" }, nil)
  must(save_control(rdir, st))
  return { ok = true, cr_id = cr_id, path = cr_abs, impact = impact }

elseif cmd == "resolve" then
  local rdir = resolve_run_dir()
  local st = must(state.load(rdir))
  local action = must(args.action, "missing action")
  local want_workspace = (args.ensure_workspace == true)
    or (
      args.ensure_workspace ~= false
      and (cfg.settings and cfg.settings.auto_prompt_on_complete ~= false)
      and (cfg.settings.session_mode ~= "current")
    )
  if action ~= "abort" and action ~= "pause_conductor" and want_workspace then
    ensure_run_workspace_alive(rdir, st, { ensure_discuss = (action == "escalate") })
  end
  local function clear_task_pending_retries(tid)
    if type(st.pending_retries) ~= "table" then return end
    for rkey, rec in pairs(st.pending_retries) do
      if type(rec) == "table" and ((tid and rec.task_id == tid) or (not tid and rec.task_id == nil)) then
        st.pending_retries[rkey] = nil
      end
    end
  end
  local task_id = args.task_id
  if not task_id then
    for _, tid in ipairs(st.task_order or {}) do
      if st.tasks[tid] and st.tasks[tid].waiting_human then
        task_id = tid
        break
      end
    end
  end

  if action == "fallback" then
    if st.conductor_paused and not task_id and not args.force then
      error("conductor switching is locked while waiting for conductor quota recovery; use 'resume_conductor' once quota resets", 0)
    end
    local prof = must(args.profile, "missing replacement profile")
    if not cfg.profiles[prof] then error("unknown profile: " .. prof, 0) end
    st.exhausted_profiles[prof] = nil
    clear_task_pending_retries(task_id)
    if task_id and st.tasks[task_id] then
      local t = st.tasks[task_id]
      if t.waiting_phase == "review" or t.waiting_role == "review" then
        st.overrides.review = prof
        t.waiting_phase = nil
        t.waiting_role = nil
        t.budget_blocked_run = nil
        t.needs_reverify = nil
        t.status = "verifying"
        state.clear_waiting(st, task_id)
        state.record_event(st, "fallback", task_id .. " review switched to " .. prof)
      elseif t.waiting_phase == "triage" or t.waiting_role == "triage" then
        st.overrides.triage = prof
        t.waiting_phase = nil
        t.waiting_role = nil
        t.budget_blocked_run = nil
        local rnd = math.max(1, tonumber(t.round) or 1)
        local rev_path = util.join_path(state.task_dir(rdir, task_id), string.format("review-%d.json", rnd))
        if t.needs_reverify == true then
          t.status = "waiting"
        elseif type(util.read_json(rev_path)) == "table" then
          t.status = "triaging"
        else
          t.status = "verifying"
        end
        state.clear_waiting(st, task_id)
        state.record_event(st, "fallback", task_id .. " triage switched to " .. prof)
      elseif t.waiting_phase == "review_arbiter" or t.waiting_role == "review_arbiter" then
        st.overrides.review_arbiter = prof
        t.waiting_phase = nil
        t.waiting_role = nil
        t.budget_blocked_run = nil
        local rnd = math.max(1, tonumber(t.round) or 1)
        local rev_path = util.join_path(state.task_dir(rdir, task_id), string.format("review-%d.json", rnd))
        if t.needs_reverify == true then
          t.status = "waiting"
        elseif type(util.read_json(rev_path)) == "table" then
          t.status = "arbitrating"
        else
          t.status = "verifying"
        end
        state.clear_waiting(st, task_id)
        state.record_event(st, "fallback", task_id .. " review_arbiter switched to " .. prof)
      else
        t.override = prof
        t.waiting_phase = nil
        t.waiting_role = nil
        t.status = "pending"
        t.budget_blocked_run = nil
        t.needs_reverify = nil
        state.clear_waiting(st, task_id)
        state.record_event(st, "fallback", task_id .. " switched to " .. prof)
      end
    else
      if st.waiting_role == "plan_review" or st.stage == "plan" or st.stage == "plan_review" then
        st.overrides.plan_review = prof
        st.waiting_role = nil
        state.record_event(st, "fallback", "plan_review switched to " .. prof)
      end
      state.clear_waiting(st)
    end
    must(save_control(rdir, st))
    if st.cloned and (args.ensure_daemon == true or (args.ensure_daemon ~= false and cfg.settings and cfg.settings.auto_prompt_on_complete ~= false and not st.freeze_dispatch and not st.conductor_paused)) then
      pcall(handoff.ensure_daemon_alive, repo_root, rdir, st)
    end
    return { ok = true, action = action, task_id = task_id, profile = prof }

  elseif action == "retry" then
    st.exhausted_profiles = {}
    local wk = st.waiting_kind
    if wk == "partial_delivery" or wk == "nothing_delivered" then
      -- Restore specified skipped tasks (validating dependency closure) or default to all skipped tasks
      local req_raw = args.tasks
      if req_raw == nil and args.task_id ~= nil and util.trim(tostring(args.task_id)) ~= "" then
        req_raw = tostring(args.task_id)
      end
      local retry_list = {}
      local retry_set = {}
      if req_raw ~= nil then
        local parsed = {}
        if type(req_raw) == "string" then
          for tok in req_raw:gmatch("[^,]+") do
            local trimmed = util.trim(tok)
            if trimmed ~= "" then parsed[#parsed + 1] = trimmed end
          end
        elseif type(req_raw) == "table" then
          for i = 1, #req_raw do
            local v = req_raw[i]
            if type(v) ~= "string" or util.trim(v) == "" then
              error("tasks must contain non-empty task ID strings", 0)
            end
            parsed[#parsed + 1] = util.trim(v)
          end
        else
          error("tasks must be a comma-separated string or array of task IDs", 0)
        end
        if #parsed == 0 then
          error("retry tasks must not be empty", 0)
        end
        local unknown = {}
        local not_skipped = {}
        for _, tid in ipairs(parsed) do
          local t = st.tasks and st.tasks[tid]
          if not t then
            unknown[#unknown + 1] = tid
          elseif t.status ~= "skipped" then
            not_skipped[#not_skipped + 1] = string.format("%s(status=%s)", tid, tostring(t.status))
          elseif not retry_set[tid] then
            retry_set[tid] = true
            retry_list[#retry_list + 1] = tid
          end
        end
        if #unknown > 0 then
          error("retry tasks contains unknown task ID(s): " .. table.concat(unknown, ", "), 0)
        end
        if #not_skipped > 0 then
          error("retry tasks contains non-skipped task(s): " .. table.concat(not_skipped, ", "), 0)
        end
        local missing_deps = {}
        for _, tid in ipairs(retry_list) do
          local t = st.tasks[tid]
          for _, dep in ipairs((t and t.depends_on) or {}) do
            local dt = st.tasks[dep]
            if not retry_set[dep] and not (dt and dt.status == "done") then
              missing_deps[#missing_deps + 1] = string.format("%s depends on %s(%s)", tid, tostring(dep), tostring(dt and dt.status or "missing"))
            end
          end
        end
        if #missing_deps > 0 then
          error("retry tasks dependency closure violated: " .. table.concat(missing_deps, "; "), 0)
        end
      else
        for _, tid in ipairs(st.task_order or {}) do
          local t = st.tasks and st.tasks[tid]
          if t and t.status == "skipped" then
            retry_set[tid] = true
            retry_list[#retry_list + 1] = tid
          end
        end
        if #retry_list == 0 then
          error("no skipped tasks available to retry for " .. tostring(wk), 0)
        end
      end

      local max_rounds = (cfg.settings and tonumber(cfg.settings.max_rounds)) or 3
      local claimed_slots = {}
      local claimed_dirs = {}
      for _, otid in ipairs(st.task_order or {}) do
        if not retry_set[otid] then
          local ot = st.tasks and st.tasks[otid]
          if ot then
            local holds_pending_wt = (ot.status == "pending")
              and type(ot.worktree_dir) == "string"
              and ot.worktree_dir ~= ""
            if dag.is_active_status(ot.status) or holds_pending_wt then
              if ot.worktree_slot ~= nil then
                claimed_slots[ot.worktree_slot] = true
              end
              if type(ot.worktree_dir) == "string" and ot.worktree_dir ~= "" then
                claimed_dirs[util.normalize_path(ot.worktree_dir)] = true
              end
            end
          end
        end
      end

      for _, tid in ipairs(retry_list) do
        local t = st.tasks[tid]
        local cur_round = tonumber(t.round) or 0
        local expected_branch = (type(t.task_branch) == "string" and t.task_branch ~= "")
          and t.task_branch
          or (tostring(st.branch or "") .. "-" .. tostring(tid))
        local wt_norm = (type(t.worktree_dir) == "string" and t.worktree_dir ~= "")
          and util.normalize_path(t.worktree_dir)
          or nil
        local slot_taken = (t.worktree_slot ~= nil and claimed_slots[t.worktree_slot])
          or (wt_norm ~= nil and claimed_dirs[wt_norm])
        local can_reuse_wt = (not slot_taken)
          and (wt_norm ~= nil)
          and git.worktree_branch_matches(t.worktree_dir, expected_branch)

        if can_reuse_wt and cur_round >= 1 then
          -- Verified exclusive worktree still checked out on this task's branch:
          -- preserve dirty WIP and keep round in [1, max_rounds-1].
          if t.worktree_slot ~= nil then claimed_slots[t.worktree_slot] = true end
          claimed_dirs[wt_norm] = true
          if type(t.base_sha) ~= "string" or t.base_sha == "" then
            t.base_sha = git.ref_sha(st.clone_dir, "refs/heads/" .. st.branch) or git.head_sha(t.worktree_dir)
          end
          t.round = math.max(1, math.min(cur_round, math.max(1, max_rounds - 1)))
        else
          -- Worktree slot was reused by another task, branch mismatched, missing, or never ran:
          -- clear stale worktree binding so dispatch_code allocates a safe worktree & fresh base_sha.
          t.worktree_slot = nil
          t.worktree_dir = nil
          t.task_branch = nil
          t.base_sha = nil
          if cur_round == 0 then
            t.round = 0
          else
            t.round = math.max(0, math.min(cur_round - 1, math.max(0, max_rounds - 1)))
          end
        end
        t.status = "pending"
        t.error_signatures = {}
        t.worker_spec_change_notice = nil
        t.worker_spec_change_round = nil
        t.spec_change_notice = nil
        t.spec_change_round = nil
        t.spec_change_result_path = nil
        t.spec_change_test_log = nil
        t.budget_blocked_run = nil
        t.needs_reverify = nil
        t.waiting_human = false
        t.waiting_kind = nil
        t.waiting_reason = nil
        t.waiting_options = {}
      end

      -- Clear stale acceptance/summary/partial-delivery state and resume working stage
      st.acceptance = nil
      st.summary_path = nil
      st.pending_push_sha = nil
      st.pending_push_token = nil
      st.pending_push_owner = nil
      if type(st.delivery_acceptances) == "table" then
        st.delivery_acceptances.partial_delivery = nil
        st.delivery_acceptances.acceptance_failed = nil
        st.delivery_acceptances.summary_failed = nil
      end
      st.stage = "working"
      state.clear_waiting(st)
      state.record_event(
        st,
        "retry",
        string.format("retrying %s gate: restored skipped task(s) %s to pending", tostring(wk), table.concat(retry_list, ", ")),
        { gate = wk, tasks = retry_list }
      )
      must(save_control(rdir, st))
      return { ok = true, action = action, gate = wk, retried_tasks = retry_list }
    elseif task_id and st.tasks[task_id] then
      clear_task_pending_retries(task_id)
      local t = st.tasks[task_id]
      if t.budget_blocked_run ~= nil or t.needs_reverify == true then
        -- Preserve budget_blocked_run / needs_reverify, round, and blocked phase so daemon 1d retries
        -- the exact blocked step (or re-verifies after a plan change) without rolling back to re-coding.
        t.waiting_phase = nil
        t.waiting_role = nil
        t.status = "waiting"
        state.clear_waiting(st, task_id)
        local step_desc = (t.budget_blocked_run and (t.budget_blocked_run.phase or t.budget_blocked_run.role)) or "reverify"
        state.record_event(
          st,
          "retry",
          string.format("retrying blocked %s step for %s", tostring(step_desc), task_id)
        )
      elseif t.waiting_phase == "review" or t.waiting_role == "review" then
        t.waiting_phase = nil
        t.waiting_role = nil
        t.status = "verifying"
        state.clear_waiting(st, task_id)
        state.record_event(st, "retry", "retrying review for " .. task_id)
      elseif t.waiting_phase == "triage" or t.waiting_role == "triage" then
        t.waiting_phase = nil
        t.waiting_role = nil
        local rnd = math.max(1, tonumber(t.round) or 1)
        local rev_path = util.join_path(state.task_dir(rdir, task_id), string.format("review-%d.json", rnd))
        if type(util.read_json(rev_path)) == "table" then
          t.status = "triaging"
        else
          t.status = "verifying"
        end
        state.clear_waiting(st, task_id)
        state.record_event(st, "retry", "retrying triage for " .. task_id)
      elseif t.waiting_phase == "review_arbiter" or t.waiting_role == "review_arbiter" then
        t.waiting_phase = nil
        t.waiting_role = nil
        local rnd = math.max(1, tonumber(t.round) or 1)
        local rev_path = util.join_path(state.task_dir(rdir, task_id), string.format("review-%d.json", rnd))
        if type(util.read_json(rev_path)) == "table" then
          t.status = "arbitrating"
        else
          t.status = "verifying"
        end
        state.clear_waiting(st, task_id)
        state.record_event(st, "retry", "retrying review_arbiter for " .. task_id)
      else
        t.waiting_phase = nil
        t.waiting_role = nil
        t.status = "pending"
        t.error_signatures = {}
        t.worker_spec_change_notice = nil
        t.worker_spec_change_round = nil
        t.spec_change_notice = nil
        t.spec_change_round = nil
        t.spec_change_result_path = nil
        t.spec_change_test_log = nil
        t.round = math.max(0, (t.round or 1) - 1)
        state.clear_waiting(st, task_id)
        state.record_event(st, "retry", "requeued " .. task_id)
      end
    else
      st.waiting_role = nil
      if st.budget_blocked_run ~= nil then
        -- Preserve run-level budget_blocked_run (e.g. summary) & stage so daemon 1d retries it directly.
        state.clear_waiting(st)
        state.record_event(
          st,
          "retry",
          string.format("retrying blocked run-level step (%s)", tostring(st.budget_blocked_run.phase or st.budget_blocked_run.role or "run"))
        )
      else
        if wk == "acceptance_failed" then
          st.acceptance = nil
          if type(st.delivery_acceptances) == "table" then
            st.delivery_acceptances.acceptance_failed = nil
          end
          if st.stage == "summary" or st.stage == "verify" then
            st.stage = "working"
          end
          state.clear_waiting(st)
          state.record_event(st, "retry", "retrying full acceptance test")
        elseif wk == "summary_failed" then
          st.summary_path = nil
          if type(st.delivery_acceptances) == "table" then
            st.delivery_acceptances.summary_failed = nil
          end
          st.stage = "working"
          state.clear_waiting(st)
          state.record_event(st, "retry", "retrying summary generation & archive")
        elseif wk == "delivery_blocked" then
          st.acceptance = nil
          st.summary_path = nil
          clear_pending_push_on_control_change(st)
          if type(st.delivery_acceptances) == "table" then
            st.delivery_acceptances.acceptance_failed = nil
            st.delivery_acceptances.summary_failed = nil
          end
          st.stage = "working"
          state.clear_waiting(st)
          state.record_event(st, "retry", "retrying acceptance & summary after delivery block")
        else
          if type(st.pending_push_sha) == "string" and st.pending_push_sha ~= "" then
            local pinfo = delivery.inspect_pending_push(cfg, st)
            if pinfo.stale then
              clear_pending_push_on_control_change(st)
            end
          end
          if st.stage == "summary" and not st.summary_path then
            st.stage = "working"
          end
          state.clear_waiting(st)
          state.record_event(st, "retry", "retrying run-level step")
        end
      end
    end
    must(save_control(rdir, st))
    if st.cloned and (args.ensure_daemon == true or (args.ensure_daemon ~= false and cfg.settings and cfg.settings.auto_prompt_on_complete ~= false and not st.freeze_dispatch and not st.conductor_paused)) then
      pcall(handoff.ensure_daemon_alive, repo_root, rdir, st)
    end
    return { ok = true, action = action, task_id = task_id }

  elseif action == "accept" then
    local wk = st.waiting_kind
    if not st.waiting_human then
      error("no waiting delivery gate to accept", 0)
    end
    if wk == "nothing_delivered" then
      error("cannot accept nothing_delivered gate: 0 tasks completed; retry skipped tasks or abort instead", 0)
    end
    st.delivery_acceptances = type(st.delivery_acceptances) == "table" and st.delivery_acceptances or {}
    local cur_sha = (st.cloned and st.clone_dir and st.branch and util.file_exists(util.join_path(st.clone_dir, ".git")))
      and git.ref_sha(st.clone_dir, "refs/heads/" .. st.branch)
      or nil
    local accept_note = args.reason and util.trim(tostring(args.reason)) or nil

    if wk == "partial_delivery" then
      local stats = dag.completion_stats(st)
      if stats.done == 0 then
        error("cannot accept partial_delivery: 0 tasks completed", 0)
      end
      st.delivery_acceptances.partial_delivery = {
        accepted = true,
        at = util.now_iso(),
        done_ids = util.deepcopy(stats.done_ids),
        skipped_ids = util.deepcopy(stats.skipped_ids),
        reason = accept_note or st.waiting_reason,
      }
      st.warnings[#st.warnings + 1] = string.format(
        "用户已接受部分交付（已完成 %d/%d，跳过: %s）",
        stats.done, stats.total, table.concat(stats.skipped_ids, ", ")
      )
      state.clear_waiting(st)
      state.record_event(st, "delivery_accepted", "user accepted partial_delivery (skipped: " .. table.concat(stats.skipped_ids, ", ") .. ")")
    elseif wk == "acceptance_failed" then
      local acc = type(st.acceptance) == "table" and st.acceptance or {}
      if acc.status == "branch_error" then
        error("cannot accept acceptance_failed caused by clone branch/worktree mismatch; fix clone and run action=retry", 0)
      end
      local baseline_sha = (type(acc.branch_sha) == "string" and acc.branch_sha ~= "") and acc.branch_sha or cur_sha
      if not delivery.is_full_commit_sha(baseline_sha) then
        error("cannot accept acceptance_failed without a valid fixed commit SHA; run action=retry", 0)
      end
      if st.is_git ~= false and st.cloned and st.clone_dir and util.file_exists(util.join_path(st.clone_dir, ".git")) then
        local resolved_base = git.ref_sha(st.clone_dir, baseline_sha)
        if resolved_base ~= baseline_sha then
          error("cannot accept acceptance_failed: baseline SHA does not resolve to itself; run action=retry", 0)
        end
      end
      st.delivery_acceptances.acceptance_failed = {
        accepted = true,
        at = util.now_iso(),
        branch_sha = baseline_sha,
        status = acc.status or "failed",
        exit_code = acc.exit_code,
        timed_out = acc.timed_out == true,
        error = acc.error,
        reason = accept_note or st.waiting_reason,
      }
      st.warnings[#st.warnings + 1] = "用户已接受全量验收测试失败现状并继续交付: " .. tostring(accept_note or st.waiting_reason or "")
      state.clear_waiting(st)
      state.record_event(st, "delivery_accepted", "user accepted acceptance_failed gate")
    elseif wk == "summary_failed" then
      st.delivery_acceptances.summary_failed = {
        accepted = true,
        at = util.now_iso(),
        branch_sha = cur_sha,
        reason = accept_note or st.waiting_reason,
      }
      st.warnings[#st.warnings + 1] = "用户已接受缺少汇总报告现状并继续交付: " .. tostring(accept_note or st.waiting_reason or "")
      st.stage = "summary"
      state.clear_waiting(st)
      state.record_event(st, "delivery_accepted", "user accepted summary_failed gate")
    else
      error("action=accept is only supported for partial_delivery, acceptance_failed, or summary_failed gates (current: " .. tostring(wk or "none") .. ")", 0)
    end
    must(save_control(rdir, st))
    return {
      ok = true,
      action = "accept",
      accepted_gate = wk,
      delivery_acceptances = st.delivery_acceptances,
    }

  elseif action == "escalate" then
    local t = task_id and st.tasks[task_id] or error("no waiting task to escalate", 0)
    local role = t.code_role or ((t.complexity == "complex") and "code_complex" or "code_simple")
    local prof = must(agent.resolve_profile(cfg, st, role, t, { ignore_exhausted = true }))
    local argv = must(agent.build_interactive_cmd(prof, {
      cwd = t.worktree_dir or st.clone_dir,
      add_dirs = { state.project_cache_dir(cfg, st.project), rdir },
      resume_session_id = t.last_session_id,
      prompt = t.last_session_id and nil or ("Inspect and fix task " .. task_id .. " in this worktree. When done, exit so the orchestrator re-runs tests and review."),
    }))
    local esc_label = st.work .. " : " .. task_id .. ":Escalate"
    local esc_meta = util.join_path(state.task_dir(rdir, task_id), string.format("meta-escalate-r%d.json", tonumber(t.round) or 1))
    os.remove(esc_meta)
    local wrapped = agent.wrap_command(cfg, {
      role = "escalated",
      task_id = task_id,
      title = esc_label,
      meta_path = esc_meta,
      cwd = t.worktree_dir or st.clone_dir,
      interactive = true,
    }, argv)
    local pane = must(rexc.spawn_pane{
      session_id = st.session_id,
      kind = "window",
      window_label = esc_label,
      label = st.work .. " : " .. task_id .. ":escalate",
      focus = true,
      command = wrapped,
      cwd = t.worktree_dir or st.clone_dir,
      keep_open = false,
    })
    t.escalated_block_id = pane.block_id
    t.escalated_meta_path = esc_meta
    -- Interactive takeover invalidates any stale budget-blocked or error-blocked review/triage step;
    -- exiting escalation will re-verify and start fresh review from the edited worktree.
    t.budget_blocked_run = nil
    t.needs_reverify = nil
    t.waiting_phase = nil
    t.waiting_role = nil
    clear_task_pending_retries(task_id)
    state.record_event(st, "escalate", "opened interactive escalation pane for " .. task_id, { block_id = pane.block_id })
    must(save_control(rdir, st))
    return { ok = true, block_id = pane.block_id, task_id = task_id }

  elseif action == "skip" then
    local blocked_downstream = {}
    if task_id and st.tasks[task_id] then
      st.tasks[task_id].status = "skipped"
      st.tasks[task_id].budget_blocked_run = nil
      st.tasks[task_id].needs_reverify = nil
      st.tasks[task_id].pending_rework_context = nil
      st.tasks[task_id].current_brief_context = nil
      st.tasks[task_id].current_brief_round = nil
      state.clear_waiting(st, task_id)
      state.record_event(st, "skip", "skipped " .. task_id)
      for _, tid in ipairs(st.task_order or {}) do
        local ot = st.tasks[tid]
        if ot and ot.status == "pending" and util.contains(ot.depends_on or {}, task_id) then
          blocked_downstream[#blocked_downstream + 1] = tid
        end
      end
      if #blocked_downstream > 0 then
        st.warnings[#st.warnings + 1] = string.format("skipped %s blocks dependent task(s): %s", task_id, table.concat(blocked_downstream, ", "))
      end
    end
    must(save_control(rdir, st))
    return { ok = true, action = action, task_id = task_id, blocked_downstream = blocked_downstream }

  elseif action == "unfreeze" then
    if st.conductor_paused then
      error("run is paused for conductor quota recovery; use action=resume_conductor instead of unfreeze", 0)
    end
    -- Sync any updated 01-spec.md & 02-plan.json from run_dir into clone_dir & task definitions
    if st.cloned and st.clone_dir then
      local cache_spec = util.join_path(rdir, "01-spec.md")
      local dst_spec = util.join_path(st.clone_dir, util.join_path(st.docs_dir or ("docs/" .. st.work), "01-spec.md"))
      if util.file_exists(cache_spec) then
        local cs = util.read_file(cache_spec)
        local ds = util.read_file(dst_spec)
        if cs and cs ~= ds then
          util.atomic_write(dst_spec, cs)
          st.spec_path = dst_spec
        end
      end
      local cache_plan = util.join_path(rdir, "02-plan.json")
      if util.file_exists(cache_plan) then
        pcall(sync_plan_into_state, rdir, st, cache_plan)
      end
    end
    -- Re-queue any task paused on `spec_change` so wf_daemon continues its next round in its preserved worktree!
    local requeued = {}
    for _, tid in ipairs(st.task_order or {}) do
      local t = st.tasks[tid]
      if t and t.status == "waiting" and t.waiting_kind == "spec_change" then
        local rnd = math.max(1, tonumber(t.spec_change_round or t.round) or 1)
        local tdir = state.task_dir(rdir, tid)
        local tri_path = util.join_path(tdir, string.format("triage-%d.json", rnd))
        local rev_path = util.join_path(tdir, string.format("review-%d.json", rnd))
        local res_path = t.spec_change_result_path or util.join_path(tdir, string.format("result-%d.md", rnd))
        local test_log = t.spec_change_test_log or util.join_path(tdir, string.format("test-%d.log", rnd))

        local ctx_lines = {
          string.format("Spec / Plan 已修订后继续执行（接续 Round %d -> Round %d）：", rnd, rnd + 1),
          "- 最新 Spec: `" .. tostring(st.spec_path or "") .. "`",
        }
        if t.spec_change_result_path or util.file_exists(res_path) then
          ctx_lines[#ctx_lines + 1] = "- 上一轮结果报告: `" .. res_path .. "`"
        end
        if t.spec_change_test_log or util.file_exists(test_log) then
          ctx_lines[#ctx_lines + 1] = "- 上一轮测试日志: `" .. test_log .. "`"
        end
        if util.file_exists(tri_path) then
          ctx_lines[#ctx_lines + 1] = "- 上一轮审查: `" .. rev_path .. "`"
          ctx_lines[#ctx_lines + 1] = "- 上一轮裁决: `" .. tri_path .. "`"
        end
        if type(t.spec_change_notice) == "string" and t.spec_change_notice ~= "" then
          ctx_lines[#ctx_lines + 1] = "- 上一轮上报的 NEEDS_SPEC_CHANGE: " .. t.spec_change_notice
        end
        ctx_lines[#ctx_lines + 1] = "请基于当前保留的 worktree 和更新后的 Spec/Owns 继续完成任务并重跑全量 `accept_cmd`。"
        t.pending_rework_context = table.concat(ctx_lines, "\n")

        t.spec_change_notice = nil
        t.spec_change_round = nil
        t.spec_change_result_path = nil
        t.spec_change_test_log = nil
        t.needs_reverify = nil
        t.status = "pending"
        t.error_signatures = {}
        state.clear_waiting(st, tid)
        requeued[#requeued + 1] = tid
      elseif t and t.status == "waiting" and t.waiting_kind == "paused" then
        t.round = math.max(0, (tonumber(t.round) or 1) - 1)
        t.status = "pending"
        state.clear_waiting(st, tid)
        requeued[#requeued + 1] = tid
      end
    end
    st.freeze_dispatch = false
    st.freeze_reason = nil
    state.clear_waiting(st)
    state.record_event(st, "unfreeze", "dispatch resumed" .. (#requeued > 0 and (" (requeued " .. table.concat(requeued, ",") .. ")") or ""))
    must(save_control(rdir, st))
    if args.ensure_daemon == true or (args.ensure_daemon ~= false and cfg.settings and cfg.settings.auto_prompt_on_complete ~= false) then
      pcall(handoff.ensure_daemon_alive, repo_root, rdir, st)
    end
    return { ok = true, freeze_dispatch = false, requeued = requeued }

  elseif action == "pause" then
    st.freeze_dispatch = true
    st.freeze_reason = args.reason or "paused by human"
    clear_pending_push_on_control_change(st)
    state.set_waiting(st, "paused", st.freeze_reason, { "unfreeze", "abort" }, nil)
    handoff.append_live_feed(rdir, "paused", st.freeze_reason)
    must(save_control(rdir, st))
    return { ok = true, paused = true, freeze_dispatch = true, reason = st.freeze_reason }

  elseif action == "extend_budget" then
    local add_inv = (cfg.settings and tonumber(cfg.settings.max_total_invocations)) or 0
    local add_sec = (cfg.settings and tonumber(cfg.settings.max_run_seconds)) or 0
    if type(st.budget_bonus) ~= "table" then
      st.budget_bonus = { invocations = 0, seconds = 0 }
    end
    if add_inv > 0 then
      st.budget_bonus.invocations = (tonumber(st.budget_bonus.invocations) or 0) + add_inv
    end
    if add_sec > 0 then
      st.budget_bonus.seconds = (tonumber(st.budget_bonus.seconds) or 0) + add_sec
    end

    local resumed = {}
    for _, tid in ipairs(st.task_order or {}) do
      local t = st.tasks[tid]
      if t
        and not (t.escalated_block_id and t.escalated_block_id ~= "")
        and t.waiting_human == true
        and t.waiting_kind == "budget"
      then
        if t.budget_blocked_run ~= nil or t.needs_reverify == true then
          -- Keep status="waiting" (non-pending) with waiting_human=false so daemon resumes
          -- the exact blocked step (or re-verifies after a plan update) without restarting coding.
          t.status = "waiting"
        elseif t.status == "waiting" then
          t.status = "pending"
        end
        state.clear_waiting(st, tid)
        resumed[#resumed + 1] = tid
      end
    end
    if st.waiting_human and st.waiting_kind == "budget" then
      state.clear_waiting(st)
    end

    local eff_inv = add_inv > 0 and (add_inv + (tonumber(st.budget_bonus.invocations) or 0)) or 0
    local eff_sec = add_sec > 0 and (add_sec + (tonumber(st.budget_bonus.seconds) or 0)) or 0
    state.record_event(
      st,
      "extend_budget",
      string.format("extended budget (+%d invocations, +%ds active runtime -> %d/%ds)", add_inv, add_sec, eff_inv, eff_sec),
      { budget_bonus = util.deepcopy(st.budget_bonus), resumed = resumed }
    )
    must(save_control(rdir, st))
    return {
      ok = true,
      action = "extend_budget",
      budget_bonus = st.budget_bonus,
      effective_max_invocations = eff_inv,
      effective_max_run_seconds = eff_sec,
      resumed = resumed,
    }

  elseif action == "pause_conductor" then
    local cprof = st.overrides.discuss or (cfg.roles.discuss and cfg.roles.discuss.profile) or "claude_opus"
    st.conductor_paused = true
    st.conductor_profile_locked = cprof
    st.freeze_dispatch = true
    st.freeze_reason = args.reason or ("conductor '" .. cprof .. "' paused for quota recovery (draining active workers, switch locked)")
    clear_pending_push_on_control_change(st)
    state.set_waiting(st, "conductor_quota", st.freeze_reason, { "resume_conductor", "abort" }, nil)
    handoff.append_live_feed(rdir, "conductor_quota", st.freeze_reason)
    must(save_control(rdir, st))
    return { ok = true, conductor_paused = true, locked_profile = cprof }

  elseif action == "resume_conductor" then
    local cprof = st.conductor_profile_locked or st.overrides.discuss or (cfg.roles.discuss and cfg.roles.discuss.profile) or "claude_opus"
    local report_path = handoff.write_recovery_report(rdir, st)
    st.conductor_paused = false
    st.conductor_profile_locked = nil
    st.pending_conductor_reports = {}
    st.exhausted_profiles[cprof] = nil
    st.freeze_dispatch = false
    st.freeze_reason = nil
    state.clear_waiting(st)
    state.record_event(st, "conductor_resumed", "conductor '" .. cprof .. "' quota recovered; processing queued worker reports (" .. report_path .. ")")
    must(save_control(rdir, st))
    local daemon_res = nil
    if args.ensure_daemon ~= false then
      daemon_res = handoff.ensure_daemon_alive(repo_root, rdir, st)
    end
    return { ok = true, conductor_paused = false, profile = cprof, recovery_report = report_path, daemon = daemon_res }

  elseif action == "abort" then
    st.stage = "aborted"
    st.budget_blocked_run = nil
    clear_pending_push_on_control_change(st)
    for _, tid in ipairs(st.task_order or {}) do
      if st.tasks[tid] then
        st.tasks[tid].budget_blocked_run = nil
        st.tasks[tid].needs_reverify = nil
        st.tasks[tid].pending_rework_context = nil
        st.tasks[tid].current_brief_context = nil
        st.tasks[tid].current_brief_round = nil
      end
    end
    state.clear_waiting(st)
    state.record_event(st, "abort", "run aborted by human")
    must(save_control(rdir, st))
    return { ok = true, stage = "aborted" }
  else
    error("unknown resolve action: " .. action, 0)
  end

elseif cmd == "push-back" then
  local rdir = resolve_run_dir()
  local st = must(state.load(rdir))
  local initial_seq = tonumber(st.control_seq) or 0
  if st.is_git == false then
    error("discussion-only run (non-git directory): nothing to push back", 0)
  end
  if st.stage == "aborted" then
    -- F018: Refused push-back MUST NOT mutate state.json, clone, or origin_repo.
    error("refused push-back (delivery gate not satisfied):\n- 需求已被终止 (stage=aborted)", 0)
  end
  if st.stage == "done" and st.pushed_back then
    -- Already completed & pushed: idempotently return success without inspecting or re-pushing clone.
    return {
      ok = true,
      already_pushed = true,
      branch = st.branch,
      pushed_sha = st.pushed_sha,
      origin_repo = st.origin_repo,
      run_dir = rdir,
    }
  end

  local function finalize_manual_push(target_sha, recovered)
    st.pushed_back = true
    st.pushed_sha = target_sha
    st.pending_push_sha = nil
    st.pending_push_token = nil
    st.pending_push_owner = nil
    st.landed_push_sha = nil
    st.completed_epoch = st.completed_epoch or os.time()
    st.stage = "done"
    state.clear_waiting(st)

    local control_changed = nil
    local ok_fin_save, err_fin_save = state.save(rdir, st, {
      is_control = true,
      require_lock = true,
      before_write = function(_, disk_st)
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
        disk_st.pushed_back = true
        disk_st.pushed_sha = target_sha
        disk_st.pending_push_sha = nil
        disk_st.pending_push_token = nil
        disk_st.pending_push_owner = nil
        disk_st.landed_push_sha = nil
        disk_st.completed_epoch = disk_st.completed_epoch or os.time()
        disk_st.stage = "done"
        state.clear_waiting(disk_st)
        local ev_msg = recovered
          and ("recovered already-pushed branch " .. tostring(disk_st.branch) .. " (" .. target_sha:sub(1, 12) .. ") on origin repo " .. tostring(disk_st.origin_repo))
          or ("pushed branch " .. tostring(disk_st.branch) .. " (" .. target_sha:sub(1, 12) .. ") to origin repo " .. tostring(disk_st.origin_repo))
        state.record_event(disk_st, "pushed_back", ev_msg)
        return true, nil, disk_st
      end,
    })
    if not ok_fin_save then
      error("push landed on origin_repo but failed to persist final state: " .. tostring(err_fin_save), 0)
    end
    if control_changed then
      error(
        "refused marking done after concurrent control update (commit " .. target_sha:sub(1, 12)
        .. " already landed on origin_repo; control state preserved):\n- "
        .. table.concat(control_changed.reasons, "\n- "),
        0
      )
    end
    return true
  end

  -- Reconcile prior pending_push_sha ONLY if it already landed on origin_repo AND current state still passes delivery gate!
  -- F018: If the delivery gate is NOT satisfied, refuse WITHOUT modifying state.json.
  if type(st.pending_push_sha) == "string" and st.pending_push_sha ~= "" and st.origin_repo and st.branch then
    local pending_sha = st.pending_push_sha
    local orig_sha = git.ref_sha(st.origin_repo, "refs/heads/" .. st.branch)
    if orig_sha and orig_sha == pending_sha then
      local ok_rec, rec_reasons = delivery.can_finalize_landed_push(cfg, rdir, st, pending_sha)
      if not ok_rec then
        error("refused push-back (delivery gate not satisfied):\n- " .. table.concat(rec_reasons or {}, "\n- "), 0)
      end
      finalize_manual_push(pending_sha, true)
      return { ok = true, already_pushed = true, recovered = true, branch = st.branch, pushed_sha = pending_sha, origin_repo = st.origin_repo, run_dir = rdir }
    end
  end

  local ok_del, reasons, detail = delivery.check(cfg, rdir, st)
  if not ok_del then
    error("refused push-back (delivery gate not satisfied):\n- " .. table.concat(reasons, "\n- "), 0)
  end
  local target_sha = detail and detail.target_sha
  if type(target_sha) ~= "string" or target_sha == "" then
    error("refused push-back: failed to resolve verified target commit SHA for " .. tostring(st.branch), 0)
  end
  if type(st.origin_repo) ~= "string" or util.trim(st.origin_repo) == "" then
    error("refused push-back: missing verified local origin_repo", 0)
  end

  -- If the exact verified target_sha already landed on origin_repo from an earlier frozen/interrupted push,
  -- complete cleanly without running git push again.
  if st.landed_push_sha == target_sha then
    local already_orig = git.ref_sha(st.origin_repo, "refs/heads/" .. st.branch)
    if already_orig and already_orig == target_sha then
      finalize_manual_push(target_sha, true)
      return { ok = true, already_pushed = true, recovered = true, branch = st.branch, target_sha = target_sha, pushed_sha = target_sha, origin_repo = st.origin_repo, run_dir = rdir }
    end
  end

  -- Atomically verify under write lock that control_seq has not changed, no other LIVE push is in progress,
  -- and latest disk state still passes delivery.check for the exact same target_sha before persisting pending_push_sha.
  local push_token = delivery.new_push_token("manual")
  local push_owner = delivery.make_push_owner("manual")
  st.pending_push_sha = target_sha
  st.pending_push_token = push_token
  st.pending_push_owner = push_owner
  local landed_in_lock_sha = nil
  local ok_pre, err_pre = state.save(rdir, st, {
    is_control = true,
    require_lock = true,
    expected_control_seq = initial_seq,
    before_write = function(_, disk_st)
      if type(disk_st) ~= "table" then
        return false, "missing disk state"
      end
      if disk_st.stage == "aborted" then
        return false, "run was aborted concurrently"
      end
      if disk_st.stage == "done" and disk_st.pushed_back == true then
        return false, "run was already pushed concurrently"
      end
      if type(disk_st.pending_push_sha) == "string" and disk_st.pending_push_sha ~= "" then
        local cur_pinfo = delivery.inspect_pending_push(cfg, disk_st)
        if cur_pinfo.active then
          return false, "another push-back is already in progress"
        end
        local cur_orig = disk_st.origin_repo and disk_st.branch
          and git.ref_sha(disk_st.origin_repo, "refs/heads/" .. disk_st.branch)
          or nil
        if cur_orig and cur_orig == disk_st.pending_push_sha then
          landed_in_lock_sha = disk_st.pending_push_sha
          return false, "prior pending push already landed on origin_repo"
        end
      end
      local ok_disk, r_disk, d_disk = delivery.check(cfg, rdir, disk_st, { ignore_pending_push = true })
      if not ok_disk then
        return false, "concurrent state change invalidated delivery: " .. table.concat(r_disk or {}, "; ")
      end
      if not d_disk or d_disk.target_sha ~= target_sha then
        return false, "demand branch target_sha changed concurrently before push"
      end
      disk_st.pending_push_sha = target_sha
      disk_st.pending_push_token = push_token
      disk_st.pending_push_owner = push_owner
      return true, nil, disk_st
    end,
  })
  if not ok_pre then
    if landed_in_lock_sha then
      local ok_rec, rec_reasons = delivery.can_finalize_landed_push(cfg, rdir, assert(state.load(rdir)), landed_in_lock_sha)
      if ok_rec then
        finalize_manual_push(landed_in_lock_sha, true)
        return { ok = true, already_pushed = true, recovered = true, branch = st.branch, pushed_sha = landed_in_lock_sha, origin_repo = st.origin_repo, run_dir = rdir }
      end
      error("refused push-back (delivery gate not satisfied):\n- " .. table.concat(rec_reasons or {}, "\n- "), 0)
    end
    error("refused push-back: " .. tostring(err_pre), 0)
  end

  local function release_own_pending_push()
    pcall(state.save, rdir, st, {
      is_control = true,
      require_lock = true,
      before_write = function(_, disk_st)
        if disk_st.pending_push_token == push_token or (disk_st.pending_push_token == nil and disk_st.pending_push_sha == target_sha) then
          disk_st.pending_push_sha = nil
          disk_st.pending_push_token = nil
          disk_st.pending_push_owner = nil
        end
        return true, nil, disk_st
      end,
    })
  end

  -- Re-read authoritative disk state immediately before calling git push so any concurrent
  -- freeze/abort/CR/plan update that arrived right after pre-push save cancels git push cleanly.
  local fresh_st, fresh_err = state.load(rdir)
  if not fresh_st then
    error("refused push-back: failed to re-read state.json before push: " .. tostring(fresh_err), 0)
  end
  if fresh_st.pending_push_sha ~= target_sha or fresh_st.pending_push_token ~= push_token then
    error("refused push-back: push reservation was superseded or cancelled by concurrent control update", 0)
  end
  local ok_f, r_f, d_f = delivery.check(cfg, rdir, fresh_st, { ignore_pending_push = true })
  if not ok_f or not d_f or d_f.target_sha ~= target_sha then
    release_own_pending_push()
    error("refused push-back: concurrent state change before push: " .. table.concat(r_f or { "target_sha changed" }, "; "), 0)
  end

  local pb_ok, pb_err = git.push_back_to_origin(st.clone_dir, st.branch, target_sha, st.origin_repo)
  local orig_sha = st.origin_repo and git.ref_sha(st.origin_repo, "refs/heads/" .. st.branch) or nil
  if not (orig_sha and orig_sha == target_sha) then
    release_own_pending_push()
    local fail_reason = pb_ok
      and string.format(
        "push-back verification failed: origin_repo refs/heads/%s is %s (expected %s)",
        tostring(st.branch), tostring(orig_sha), tostring(target_sha)
      )
      or tostring(pb_err)
    error(fail_reason, 0)
  end

  finalize_manual_push(target_sha, false)
  if not args.skip_prompt and cfg.settings and cfg.settings.auto_prompt_on_complete ~= false then
    local rex_bin = (os.getenv("HOME") or "") .. "/.local/bin/rex"
    if not util.file_exists(rex_bin) then rex_bin = "rex" end
    pcall(function()
      rex.exec.start({ rex_bin, "do", "wf_cleanup_prompt", "run_dir=" .. rdir }, { detach = true })
    end)
  end
  return { ok = true, branch = st.branch, target_sha = target_sha, pushed_sha = target_sha, origin_repo = st.origin_repo, run_dir = rdir }

elseif cmd == "cleanup" then
  local rdir = util.normalize_path(resolve_run_dir())
  local mode = args.mode or "all"
  if mode ~= "all" and mode ~= "clone" then
    error("invalid cleanup mode (expected all or clone): " .. tostring(mode), 0)
  end
  local st = must(state.load(rdir))
  if not args.force and st.stage ~= "done" and st.stage ~= "aborted" then
    error("cannot cleanup run in stage '" .. tostring(st.stage) .. "' (only done/aborted allowed; pass force=true to override)", 0)
  end
  -- Refuse if daemon lock is held by an alive process (for done/aborted runs, let an idling daemon exit cleanly first)
  local lp = state.lock_path(rdir)
  if util.file_exists(lp) then
    local lock = util.read_json(lp)
    local dpid = lock and tonumber(lock.pid)
    if dpid and util.is_pid_alive(dpid) then
      if (st.stage == "done" or st.stage == "aborted") and not st.pending_completion_notify then
        for _ = 1, 12 do
          if not util.is_pid_alive(dpid) then break end
          if rex.sleep then rex.sleep(0.2) else rex.exec({ "sleep", "0.2" }) end
        end
        if util.is_pid_alive(dpid) then
          rex.exec({ "kill", "-TERM", tostring(math.floor(dpid)) })
          if rex.sleep then rex.sleep(0.2) else rex.exec({ "sleep", "0.2" }) end
        end
        if not util.is_pid_alive(dpid) then
          state.release_lock(rdir)
        end
      end
      if util.is_pid_alive(dpid) then
        error("cannot cleanup while daemon is still running (pid " .. tostring(dpid) .. ")", 0)
      end
    end
  end

  local cache_root = util.normalize_path(util.expand_home((cfg.settings and cfg.settings.cache_root) or "~/.aiworkflow"))
  local work_root = util.normalize_path(util.expand_home((cfg.settings and cfg.settings.work_root) or "~/aiw"))

  -- Guard strict containment so tampered state.json can never delete outside roots
  if not util.starts_with(rdir, cache_root .. "/") then
    error("refusing to cleanup run_dir outside cache_root: " .. rdir, 0)
  end

  local removed = {}
  if st.is_git ~= false and st.cloned and st.clone_dir then
    local clone_dir = util.normalize_path(st.clone_dir)
    if not util.starts_with(clone_dir, work_root .. "/") then
      error("refusing to cleanup clone_dir outside work_root: " .. clone_dir, 0)
    end
    if st.stage == "done" and not args.force and st.origin_repo and st.branch then
      local chk = rex.exec({ "git", "rev-parse", "--verify", "refs/heads/" .. st.branch }, { cwd = st.origin_repo })
      if not chk or not chk.ok then
        error("refusing to delete clone: branch '" .. st.branch .. "' not found on origin repo " .. st.origin_repo, 0)
      end
    end
    local wt_root = clone_dir .. ".worktrees"
    if util.file_exists(util.join_path(clone_dir, ".git")) then
      rex.exec({ "git", "worktree", "prune" }, { cwd = clone_dir })
    end
    if util.file_exists(wt_root) or rex.exec({ "test", "-d", wt_root }).ok then
      local rw = rex.exec({ "rm", "-rf", wt_root })
      if not rw or not rw.ok then error("failed to remove worktrees dir: " .. wt_root, 0) end
      removed[#removed + 1] = wt_root
    end
    local rc = rex.exec({ "rm", "-rf", clone_dir })
    if not rc or not rc.ok then error("failed to remove clone dir: " .. clone_dir, 0) end
    removed[#removed + 1] = clone_dir
  end

  if mode == "all" then
    -- Close this completed/aborted run's board & any leftover non-Discuss blocks if no active run shares them
    if st.session_id and st.session_id ~= "" then
      local live_b = board.find_live_board_block(rdir, st)
      if live_b and live_b.block_id then
        local shared_with_active = false
        for _, entry in ipairs(state.list_runs(cfg)) do
          local ost = entry.state
          if ost and entry.rdir and util.normalize_path(entry.rdir) ~= rdir
            and ost.session_id == st.session_id
            and ost.stage ~= "done" and ost.stage ~= "aborted"
          then
            local orec = util.read_json(board.board_record_path(entry.rdir))
            if orec and orec.block_id == live_b.block_id then
              shared_with_active = true
              break
            end
          end
        end
        if not shared_with_active then
          pcall(rexc.close_block, st.session_id, live_b.block_id)
        end
      end
      pcall(board.sweep_stale_run_blocks, cfg, "", st, { sweep_all_finished = true })
    end
    local rr = rex.exec({ "rm", "-rf", rdir })
    if not rr or not rr.ok then error("failed to remove cache dir: " .. rdir, 0) end
    removed[#removed + 1] = rdir
  else
    st.cloned = false
    st.clone_dir = nil
    st.cleaned_clone_at = util.now_iso()
    state.record_event(st, "cleanup_clone", "removed clone & worktrees; kept cache logs")
    must(save_control(rdir, st))
  end

  return { ok = true, run_id = st.run_id, mode = mode, removed = removed }

elseif cmd == "discard" then
  local rdir = util.normalize_path(resolve_run_dir())
  local close_session = (args.close_session ~= false)
  local st = must(state.load(rdir))

  local cache_root = util.normalize_path(util.expand_home((cfg.settings and cfg.settings.cache_root) or "~/.aiworkflow"))
  local work_root = util.normalize_path(util.expand_home((cfg.settings and cfg.settings.work_root) or "~/aiw"))
  if not util.starts_with(rdir, cache_root .. "/") then
    error("refusing to discard run_dir outside cache_root: " .. rdir, 0)
  end

  -- 1. Mark aborted first so any waking daemon stops immediately
  st.stage = "aborted"
  state.clear_waiting(st)
  state.record_event(st, "discard", "aborted and discarding run")
  pcall(save_control, rdir, st)

  -- 2. Stop live wf_daemon if running
  local killed_daemon = false
  local lp = state.lock_path(rdir)
  if util.file_exists(lp) then
    local lock = util.read_json(lp)
    local dpid = lock and tonumber(lock.pid)
    if dpid and dpid > 0 and util.is_pid_alive(dpid) then
      rex.exec({ "kill", "-TERM", tostring(math.floor(dpid)) })
      for _ = 1, 15 do
        if not util.is_pid_alive(dpid) then break end
        if rex.sleep then rex.sleep(0.1) else rex.exec({ "sleep", "0.1" }) end
      end
      if util.is_pid_alive(dpid) then
        rex.exec({ "kill", "-KILL", tostring(math.floor(dpid)) })
      end
      killed_daemon = true
    end
    state.release_lock(rdir)
  end

  -- 3. Best-effort close any active worker panes & live progress board pane
  for _, rec in pairs(st.active_runs or {}) do
    if rec.block_id then
      pcall(rexc.close_block, st.session_id, rec.block_id)
    end
  end
  local live_board = board.find_live_board_block(rdir, st)
  if live_board and live_board.block_id then
    pcall(rexc.close_block, st.session_id, live_board.block_id)
  end

  -- 4. Remove clone, worktrees, scratch dir (if _scratch), and run cache dir
  local removed = {}
  local candidate_clone = st.clone_dir and util.normalize_path(st.clone_dir) or nil
  if not candidate_clone and st.is_git ~= false and st.project and st.project ~= "_scratch" and st.work then
    local maybe = util.normalize_path(util.join_path(work_root, st.project, st.work))
    if util.file_exists(util.join_path(maybe, ".git")) then
      candidate_clone = maybe
    end
  end
  if candidate_clone then
    if not util.starts_with(candidate_clone, work_root .. "/") then
      error("refusing to discard clone_dir outside work_root: " .. candidate_clone, 0)
    end
    local wt_root = candidate_clone .. ".worktrees"
    if util.file_exists(util.join_path(candidate_clone, ".git")) then
      rex.exec({ "git", "worktree", "prune" }, { cwd = candidate_clone })
    end
    if util.file_exists(wt_root) or rex.exec({ "test", "-d", wt_root }).ok then
      local rw = rex.exec({ "rm", "-rf", wt_root })
      if not rw or not rw.ok then error("failed to remove worktrees dir: " .. wt_root, 0) end
      removed[#removed + 1] = wt_root
    end
    if util.file_exists(candidate_clone) or rex.exec({ "test", "-d", candidate_clone }).ok then
      local rc = rex.exec({ "rm", "-rf", candidate_clone })
      if not rc or not rc.ok then error("failed to remove clone dir: " .. candidate_clone, 0) end
      removed[#removed + 1] = candidate_clone
    end
  end

  if st.project == "_scratch" and st.origin_repo then
    local scratch_dir = util.normalize_path(st.origin_repo)
    if util.starts_with(scratch_dir, cache_root .. "/_scratch/") then
      local rs = rex.exec({ "rm", "-rf", scratch_dir })
      if rs and rs.ok then removed[#removed + 1] = scratch_dir end
    end
  end

  local rr = rex.exec({ "rm", "-rf", rdir })
  if not rr or not rr.ok then error("failed to remove cache dir: " .. rdir, 0) end
  removed[#removed + 1] = rdir

  -- 5. Close dedicated Rex workspace (never close shared sessions like Work / Normal!)
  local session_closed = false
  if close_session and st.session_id and st.session_id ~= "" then
    local sres = rexc.list_sessions()
    local target_label = nil
    local fallback_sid = nil
    if sres and sres.sessions then
      for _, s in ipairs(sres.sessions) do
        if s.session_id == st.session_id then
          target_label = s.label or ""
        else
          if s.label == "Work" then
            fallback_sid = s.session_id
          elseif not fallback_sid and s.label == "Normal" then
            fallback_sid = s.session_id
          elseif not fallback_sid then
            fallback_sid = s.session_id
          end
        end
      end
    end
    local is_dedicated = target_label ~= nil and (
      util.starts_with(target_label, tostring(st.work) .. " · ")
      or util.starts_with(target_label, "wf:" .. tostring(st.project) .. "/")
    )
    if is_dedicated then
      if fallback_sid and args.focus_fallback ~= false and (cfg.settings and cfg.settings.auto_prompt_on_complete ~= false) then
        pcall(rexc.focus_session_on_clients, fallback_sid)
      end
      if rex.session_id == st.session_id then
        -- Caller is inside the workspace being closed: destroy asynchronously after returning!
        local rex_bin = (os.getenv("HOME") or "") .. "/.local/bin/rex"
        if not util.file_exists(rex_bin) then rex_bin = "rex" end
        pcall(function()
          rex.exec.start({ "sh", "-c", 'sleep 0.2; exec "$1" kill "$2"', "wf-kill-self", rex_bin, st.session_id }, { detach = true })
        end)
        session_closed = true
      else
        local dres, derr = rexc.destroy_session(st.session_id)
        session_closed = (dres ~= nil)
        if not dres then
          -- Fallback via rex kill CLI
          local rex_bin = (os.getenv("HOME") or "") .. "/.local/bin/rex"
          if not util.file_exists(rex_bin) then rex_bin = "rex" end
          local kr = rex.exec({ rex_bin, "kill", st.session_id })
          session_closed = (kr ~= nil and kr.ok == true)
        end
      end
    end
  end

  return {
    ok = true,
    run_id = st.run_id,
    killed_daemon = killed_daemon,
    session_closed = session_closed,
    removed = removed,
  }

elseif cmd == "stream-view" then
  stream_view.run_stdin_filter(args.cwd)
  return nil

elseif cmd == "reopen" then
  local rdir = resolve_run_dir()
  local st = must(state.load(rdir))
  local ws_res = ensure_run_workspace_alive(rdir, st, {
    ensure_discuss = (args.ensure_discuss ~= false),
    spawn_discuss = args.spawn_discuss,
  })
  local board_res = nil
  if args.open_board ~= false then
    local ok_b, bres = pcall(board.ensure_open, cfg, repo_root, rdir, st, {
      restart = ws_res.reopened_session or ws_res.reopened_discuss,
    })
    if ok_b then board_res = bres end
  end
  local daemon_res = nil
  if args.ensure_daemon ~= false
    and st.is_git ~= false
    and st.cloned == true
    and (st.stage == "dispatch" or st.stage == "working" or st.stage == "verify")
    and not st.waiting_human
    and not st.freeze_dispatch
    and not st.conductor_paused
  then
    daemon_res = handoff.ensure_daemon_alive(repo_root, rdir, st)
  end
  local focus_res = nil
  if (args.focus == true or args.focus == "true") and (cfg.settings and cfg.settings.auto_prompt_on_complete ~= false) then
    focus_res = rexc.focus_session_on_clients(st.session_id, st.discuss_window_id)
  end
  return {
    ok = true,
    run_id = st.run_id,
    stage = st.stage,
    session_id = st.session_id,
    discuss_block_id = st.discuss_block_id,
    discuss_window_id = st.discuss_window_id,
    reopened_session = ws_res.reopened_session,
    reopened_discuss = ws_res.reopened_discuss,
    handoff_path = ws_res.handoff_path,
    board_block_id = board_res and board_res.block_id or nil,
    daemon = daemon_res,
    focus = focus_res,
    formatted = state.format_status(st),
  }

elseif cmd == "board" then
  local rdir = resolve_run_dir()
  if args.open == true or args.open == "true" then
    local st = must(state.load(rdir))
    local ws_res = ensure_run_workspace_alive(rdir, st, {
      ensure_discuss = (args.ensure_discuss ~= false),
      spawn_discuss = args.spawn_discuss,
    })
    local bres = must(board.ensure_open(cfg, repo_root, rdir, st, {
      interval = args.interval,
      focus = args.focus == true or args.focus == "true",
      relocate = args.relocate == true or args.relocate == "true",
      restart = (args.restart == true or args.restart == "true") or ws_res.reopened_session,
    }))
    if (args.focus == true or args.focus == "true") and (cfg.settings and cfg.settings.auto_prompt_on_complete ~= false) then
      bres.focus = rexc.focus_session_on_clients(st.session_id, st.discuss_window_id)
    end
    bres.session_id = st.session_id
    bres.reopened_session = ws_res.reopened_session
    return bres
  elseif args.once == true or args.once == "true" then
    local st = must(state.load(rdir))
    local lines = board.render_run_box(cfg, rdir, st, {
      columns = tonumber(args.columns) or 110,
      rows = tonumber(args.rows) or 20,
      interval = tonumber(args.interval) or 2,
      inspect_worktrees = args.inspect_worktrees ~= false,
    })
    return { ok = true, lines = lines, rendered = table.concat(lines, "\n") }
  end
  return board.watch(cfg, rdir, {
    interval = args.interval,
    block_id = args.block_id,
    max_ticks = args.max_ticks,
  })

elseif cmd == "reconcile" then
  local rdir = resolve_run_dir()
  local st = must(state.load(rdir))
  daemon.reconcile_once({ cfg = cfg, st = st, rdir = rdir })
  return { ok = true, stage = st.stage, formatted = state.format_status(st) }

elseif cmd == "daemon" or cmd == "watch" then
  local rdir = resolve_run_dir()
  local res, err = daemon.run_daemon(cfg, rdir)
  if err then error(err, 0) end
  return res

else
  error("unknown command: " .. tostring(cmd), 0)
end
