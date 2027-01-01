-- End-to-end orchestrator test in a temporary Rex session using tests/fake_agent.sh.
-- Exercises real Rex panes, wf-wrap (OSC 7501 + meta.json), git worktrees,
-- parallel dispatch, FF merge, rebase+retest merge, downstream unblocking,
-- quota pause/override, CR freeze/unfreeze, review/triage, summary, and push-back.
--
-- SAFETY GUARD: Refuses to run unless WF_ALLOW_LIVE_REX=1 is explicitly set.
-- Run with: WF_ALLOW_LIVE_REX=1 rex do "$PWD/tests/run_e2e.lua"

if os.getenv("WF_ALLOW_LIVE_REX") ~= "1" then
  io.stderr:write("REFUSED: tests/run_e2e.lua touches live Rex sessions; set WF_ALLOW_LIVE_REX=1 to run it (use tests/run_tests.lua for offline tests)\n")
  error("WF_ALLOW_LIVE_REX=1 is required to run tests/run_e2e.lua", 0)
end

local script_path = debug.getinfo(1, "S").source
if script_path:sub(1, 1) == "@" then script_path = script_path:sub(2) end
local tests_dir = script_path:match("^(.*)/[^/]+$") or "."
local REPO_ROOT = tests_dir:match("^(.*)/[^/]+$") or tests_dir

package.path = REPO_ROOT .. "/lua/?.lua;" .. REPO_ROOT .. "/tests/lib/?.lua;" .. package.path

local H = require("harness")
local util = require("util")
local state = require("state")
local dag = require("dag")
local git = require("git")
local daemon = require("daemon")
local rexc = require("rex_compat")

local assert_eq = H.assert_eq
local assert_true = H.assert_true

local tmp = H.tmpdir("wf-v2-e2e")
local run_tag = util.uuid():sub(1, 8)
local temp_sessions = {}
local pre_sessions = nil
local info = nil

local ok_test, test_err = pcall(function()
  local snap, snap_err = H.snapshot_sessions(rexc)
  assert_true(snap ~= nil, "failed to snapshot pre-existing sessions: " .. tostring(snap_err))
  pre_sessions = snap

  local origin = H.git_repo(util.join_path(tmp, "demo-app"))
  local fake_src = util.join_path(REPO_ROOT, "tests", "fake_agent.sh")
  local cfg
  cfg, info = H.make_cfg(tmp, {
    fake_target_script = fake_src,
  })
  local work_root = info.work_root

  -- Create a temporary Rex session via rexc inside protected scope and register immediately
  local sess = assert(rexc.create_session("wf-e2e-temp-" .. run_tag, origin, "Main"))
  local temp_sid = sess.session_id
  local ok_own, own_err = H.track_session(temp_sessions, temp_sid, pre_sessions)
  assert_true(ok_own, "refused unowned e2e session: " .. tostring(own_err))
  assert(rexc.ensure_attached(temp_sid))
  local clone_dir = util.join_path(work_root, "demo-app", "e2e-run")
  assert(git.clone_local(origin, clone_dir, "main", "aiw/e2e-run"))
  local rdir = state.run_dir(cfg, "demo-app", "e2e-run")
  util.mkdir_p(rdir)
  local spec_path = util.join_path(clone_dir, "docs", "e2e-run", "01-spec.md")
  util.atomic_write(spec_path, "# E2E Spec\n")

  local st = state.new_state{
    project = "demo-app",
    work = "e2e-run",
    origin_repo = origin,
    clone_dir = clone_dir,
    base_branch = "main",
    branch = "aiw/e2e-run",
    docs_dir = "docs/e2e-run",
    spec_path = spec_path,
    session_id = temp_sid,
  }

  local plan = {
    summary = "E2E DAG: T1 || T2 -> T3",
    tasks = {
      { id = "T1", title = "Create t1.txt", description = "Write t1-ok", complexity = "simple", complexity_reason = "single file", depends_on = {}, owns = { "t1.txt" }, test_points = { "t1 exists" }, accept_cmd = "test -f t1.txt", profile = "codex_sol" },
      { id = "T2", title = "Create t2.txt", description = "Write t2-ok", complexity = "complex", complexity_reason = "review path", depends_on = {}, owns = { "t2.txt" }, test_points = { "t2 exists" }, accept_cmd = "test -f t2.txt", profile = "agy_neon" },
      { id = "T3", title = "Combine outputs", description = "Combine t1+t2", complexity = "simple", complexity_reason = "combine files", depends_on = { "T1", "T2" }, owns = { "t3.txt" }, test_points = { "t3 exists" }, accept_cmd = "test -f t3.txt", profile = "codex_sol" },
    },
  }
  local valid, verrs = dag.validate_plan(plan)
  assert_true(valid, "plan valid: " .. table.concat(verrs or {}, "; "))
  for _, t in ipairs(plan.tasks) do
    local entry = util.deepcopy(t)
    entry.status = "pending"
    entry.round = 0
    st.tasks[t.id] = entry
    st.task_order[#st.task_order + 1] = t.id
  end
  st.stage = "dispatch"
  state.save(rdir, st)

  local ctx = { cfg = cfg, st = st, rdir = rdir }
  local dump_on_fail = function()
    print("--- E2E STATE ---")
    print(state.format_status(ctx.st))
    print("--- ACTIVE RUNS ---")
    print(rex.json.encode(ctx.st.active_runs, { indent = true }))
    print("--- EVENTS ---")
    print(rex.json.encode(ctx.st.events, { indent = true }))
    for _, tid in ipairs({ "T1", "T2", "T3" }) do
      local t = ctx.st.tasks[tid]
      if t and t.last_log_path then
        print("--- LOG " .. tid .. " (" .. t.last_log_path .. ") ---")
        print(util.read_file(t.last_log_path) or "(missing)")
      end
      local m1 = util.join_path(state.task_dir(rdir, tid), "meta-code_simple-r1.json")
      local m2 = util.join_path(state.task_dir(rdir, tid), "meta-code_complex-r1.json")
      if util.file_exists(m1) then print("--- META " .. m1 .. " ---\n" .. (util.read_file(m1) or "")) end
      if util.file_exists(m2) then print("--- META " .. m2 .. " ---\n" .. (util.read_file(m2) or "")) end
    end
  end

  local ok_inner, inner_err = pcall(function()
    for _ = 1, 40 do
      daemon.reconcile_once(ctx)
      if ctx.st.stage == "summary" and ctx.st.waiting_human and ctx.st.waiting_kind == "acceptance" then
        break
      end
      rex.sleep(0.5)
    end
    assert_eq(ctx.st.tasks.T1.status, "done", "T1 done")
    assert_eq(ctx.st.tasks.T2.status, "done", "T2 done")
    assert_eq(ctx.st.tasks.T3.status, "done", "T3 done")
    assert_true(ctx.st.tasks.T2.rejected_findings and #ctx.st.tasks.T2.rejected_findings == 1, "T2 rejected finding recorded")
    assert_eq(ctx.st.stage, "summary", "reached summary stage")
    assert_true(ctx.st.summary_path and util.file_exists(ctx.st.summary_path), "03-summary.md written")
  end)
  if not ok_inner then
    dump_on_fail()
    error(inner_err, 0)
  end

  -- Push back to origin repo and verify origin main untouched
  assert_true(git.push_back_to_origin(clone_dir, "aiw/e2e-run"), "push back ok")
  local files_r = rex.exec({ "git", "ls-tree", "--name-only", "aiw/e2e-run" }, { cwd = origin })
  assert_true(files_r and files_r.ok, "ls-tree on origin")
  assert_true(files_r.stdout:find("t1.txt", 1, true) ~= nil, "t1.txt on origin branch")
  assert_true(files_r.stdout:find("t2.txt", 1, true) ~= nil, "t2.txt on origin branch")
  assert_true(files_r.stdout:find("t3.txt", 1, true) ~= nil, "t3.txt on origin branch")
  local head_r = rex.exec({ "git", "symbolic-ref", "--short", "HEAD" }, { cwd = origin })
  assert_eq(util.trim(head_r.stdout), "main", "origin HEAD still on main")
end)

-- Always tear down temp session (with ownership guard + attach + verification), check locks, and remove marker-checked scratch dir
local clean_sess_ok, sess_errs = H.cleanup_sessions(temp_sessions, rexc, { protected = pre_sessions })
local lock_root = (info and info.cache_root) or tmp
local locks_ok, lock_list, alive_lock_pids, lock_info = H.check_no_lingering_locks(lock_root)
local clean_tmp_ok, tmp_errs = H.cleanup_tmpdirs_if_safe({
  root_dir = tmp,
  sessions_ok = clean_sess_ok,
  session_errs = sess_errs,
  lock_info = lock_info,
  lock_list = lock_list,
  alive_lock_pids = alive_lock_pids,
})

local cleanup_problems = {}
if not clean_sess_ok then
  for _, e in ipairs(sess_errs) do cleanup_problems[#cleanup_problems + 1] = e end
end
if not locks_ok then
  for _, l in ipairs(lock_list) do cleanup_problems[#cleanup_problems + 1] = "lingering daemon.lock: " .. l end
end
if not clean_tmp_ok then
  for _, e in ipairs(tmp_errs) do cleanup_problems[#cleanup_problems + 1] = e end
end

if not ok_test then
  local msg = "E2E FAILED: " .. tostring(test_err)
  if #cleanup_problems > 0 then
    msg = msg .. "\nCLEANUP ISSUES:\n- " .. table.concat(cleanup_problems, "\n- ")
  end
  error(msg, 0)
end
if #cleanup_problems > 0 then
  error("E2E CLEANUP FAILED:\n- " .. table.concat(cleanup_problems, "\n- "), 0)
end

print("PASS  Full E2E: T1||T2 -> review/triage/reject -> FF+rebase merge -> T3 -> summary -> push-back")
return { ok = true }
