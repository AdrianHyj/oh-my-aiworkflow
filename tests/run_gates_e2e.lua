-- Comprehensive E2E gate & live-daemon test suite for oh-my-aiworkflow v2.
-- Exercises real Rex sessions, real wf-wrap panes + OSC 7501, live background wf_daemon,
-- quota pause/override & auto-fallback, CR freeze/unfreeze, merge conflict resolution,
-- rebase merge-test failure rework, thrashing breaker, scope drift, lockfile detection,
-- crash recovery (stale lock + vanished block), budget gate, and bin/wf CLI round-trip.
--
-- SAFETY GUARD: Refuses to run unless WF_ALLOW_LIVE_REX=1 is explicitly set.
-- Run with: WF_ALLOW_LIVE_REX=1 rex do "$PWD/tests/run_gates_e2e.lua"

if os.getenv("WF_ALLOW_LIVE_REX") ~= "1" then
  io.stderr:write("REFUSED: tests/run_gates_e2e.lua touches live Rex sessions; set WF_ALLOW_LIVE_REX=1 to run it (use tests/run_tests.lua for offline tests)\n")
  error("WF_ALLOW_LIVE_REX=1 is required to run tests/run_gates_e2e.lua", 0)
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

local temp_sessions = {}
local session_audit_errs = {}
local tracked_pids = {}
local run_tag = util.uuid():sub(1, 8)

local assert_eq = H.assert_eq
local assert_true = H.assert_true

local tmp = H.tmpdir("wf-gates")
local pre_sessions, pre_snap_err = H.snapshot_sessions(rexc)
if not pre_sessions then
  H.cleanup_all()
  error("failed to snapshot pre-existing Rex sessions: " .. tostring(pre_snap_err), 0)
end

local function register_temp_session(sid, label, snap)
  local ok_own, own_err = H.track_session(temp_sessions, sid, snap or pre_sessions)
  assert_true(ok_own, tostring(label or "temp session") .. " ownership check failed: " .. tostring(own_err))
  return sid
end

local function expected_new_meta(cfg_obj, args_tbl)
  local work = util.slugify(args_tbl.work or "")
  local repo_raw = args_tbl.repo or "__empty__"
  local project
  if repo_raw == "__empty__" or util.trim(repo_raw) == "" then
    project = "_scratch"
  else
    project = util.basename(util.normalize_path(util.expand_home(util.trim(repo_raw))))
  end
  return {
    work = work,
    project = project,
    run_dir = state.run_dir(cfg_obj, project, work),
    workspace_label = work .. " · " .. project,
  }
end

local function run_guarded_wf(tmp_repo, args_tbl, g_opts)
  g_opts = g_opts or {}
  local res = H.run_with_session_guard(temp_sessions, rexc, function()
    return rex.exec({
      "rex", "do", util.join_path(tmp_repo, "lua", "main.lua"),
      "--args", rex.json.encode(args_tbl),
    }, { timeout = g_opts.timeout or 20 })
  end, {
    label = g_opts.label or ("wf " .. tostring(args_tbl.cmd)),
    expected_workspace_label = g_opts.expected_workspace_label,
    existing_session_id = g_opts.existing_session_id,
    run_dir = g_opts.run_dir,
    protected = pre_sessions,
    audit_errors = session_audit_errs,
    expect_new_session = g_opts.expect_new_session,
    parse_json = g_opts.parse_json,
  })
  if g_opts.expect_failure == true then
    assert_true(res.reconcile_ok, tostring(g_opts.label or args_tbl.cmd) .. " session reconciliation failed: " .. table.concat(res.reconcile_errors or {}, "; "))
    return res.raw, res
  end
  assert_true(res.ok, tostring(g_opts.label or args_tbl.cmd) .. " failed: " .. tostring(res.error))
  return res.parsed, res
end

local function make_repo(name, init_files_cmd)
  local dir = util.join_path(tmp, "repos", name)
  return H.git_repo(dir, { init_cmd = init_files_cmd })
end

local function make_session(label, cwd)
  local snap, snap_err = H.snapshot_sessions(rexc)
  assert_true(snap ~= nil, "failed to snapshot sessions before " .. tostring(label) .. ": " .. tostring(snap_err))
  local s = assert(rexc.create_session(label, cwd, "Main"))
  register_temp_session(s.session_id, label, snap)
  assert(rexc.ensure_attached(s.session_id))
  return s.session_id
end

local function make_fake_bin(tag, script_body)
  return H.make_fake_bin(util.join_path(tmp, "fakebin-" .. tag), script_body)
end

local function make_cfg(tag, fake_dir, overrides)
  local cfg = H.make_cfg(tmp, {
    tag = tag,
    fake_bin_dir = fake_dir,
    overrides = overrides,
  })
  return cfg
end

local function make_repo_cfg(tag, cfg)
  return H.make_repo_cfg(util.join_path(tmp, "repo-cfg-" .. tag), cfg)
end

local function init_run(cfg, origin, work, sid, tasks)
  local project = util.basename(origin)
  local clone_dir = util.join_path(cfg.settings.work_root, project, work)
  assert(git.clone_local(origin, clone_dir, "main", "aiw/" .. work))
  local rdir = state.run_dir(cfg, project, work)
  util.mkdir_p(rdir)
  local spec_path = util.join_path(clone_dir, "docs", work, "01-spec.md")
  util.atomic_write(spec_path, "# Spec for " .. work .. "\n")
  local st = state.new_state{
    project = project,
    work = work,
    origin_repo = origin,
    clone_dir = clone_dir,
    base_branch = "main",
    branch = "aiw/" .. work,
    docs_dir = "docs/" .. work,
    spec_path = spec_path,
    session_id = sid,
  }
  local ok, errs = dag.validate_plan({ summary = work, tasks = tasks })
  assert_true(ok, "plan invalid: " .. table.concat(errs or {}, "; "))
  for _, t in ipairs(tasks) do
    local entry = util.deepcopy(t)
    entry.status = "pending"
    entry.round = 0
    entry.touches_lockfile = dag.task_touches_lockfile(entry, cfg.settings.lockfile_patterns)
    st.tasks[t.id] = entry
    st.task_order[#st.task_order + 1] = t.id
  end
  st.stage = "dispatch"
  assert(state.save(rdir, st))
  return { cfg = cfg, st = st, rdir = rdir }
end

local function drive_until(ctx, pred, max_iters)
  for _ = 1, (max_iters or 40) do
    daemon.reconcile_once(ctx)
    if pred(ctx.st) then return true end
    rex.sleep(0.35)
  end
  return false
end

local test = H.test

-- Helper standard fake script (writes file for T1/T2, passes review, emits summary)
local function std_fake_body()
  return [[#!/bin/sh
tool=$(basename "$0")
prompt="$*"
out_file=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then out_file="$arg"; fi
  prev="$arg"
done
case "$prompt" in
  *"Implementer"*)
    if printf '%s' "$prompt" | grep -q "/tasks/T1/"; then echo "t1" > t1.txt; fi
    if printf '%s' "$prompt" | grep -q "/tasks/T2/"; then echo "t2" > t2.txt; fi
    echo '{"session_id":"s1","thread_id":"t1","conversation_id":"c1","result":"DONE","response":"DONE"}'
    ;;
  *"Independent Reviewer"*)
    json='{"verdict":"pass","summary":"ok","test_coverage_ok":true,"findings":[]}'
    [ -n "$out_file" ] && printf '%s\n' "$json" > "$out_file"
    printf '%s\n' "$json"
    ;;
  *"Aggregator"*)
    printf '# Summary\nDone.\n'
    ;;
esac
]]
end

-- A. Quota pause -> sibling keeps running -> manual fallback override -> completes
test("Quota exhaustion pauses only affected task; sibling continues; fallback completes", function()
  local marker = util.join_path(tmp, "quota-hit-A")
  local fdir = make_fake_bin("A", [[#!/bin/sh
tool=$(basename "$0")
prompt="$*"
out_file=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then out_file="$arg"; fi
  prev="$arg"
done
case "$prompt" in
  *"Implementer"*)
    if printf '%s' "$prompt" | grep -q "/tasks/T1/"; then
      if [ "$tool" = "agy" ]; then
        echo "quota exhausted: try again at 2026-12-30 10:00" >&2
        exit 1
      fi
      echo "t1-fallback" > t1.txt
    elif printf '%s' "$prompt" | grep -q "/tasks/T2/"; then
      echo "t2-ok" > t2.txt
    fi
    echo '{"session_id":"s1","thread_id":"t1","conversation_id":"c1","result":"DONE","response":"DONE"}'
    ;;
  *"Independent Reviewer"*)
    json='{"verdict":"pass","summary":"ok","test_coverage_ok":true,"findings":[]}'
    [ -n "$out_file" ] && printf '%s\n' "$json" > "$out_file"
    printf '%s\n' "$json"
    ;;
  *"Aggregator"*)
    printf '# Summary A\n'
    ;;
esac
]])
  local cfg = make_cfg("A", fdir)
  local origin = make_repo("repoA")
  local sid = make_session("wf-gate-A", origin)
  local ctx = init_run(cfg, origin, "quota-manual", sid, {
    { id = "T1", title = "AGY task", description = "d", complexity = "complex", depends_on = {}, owns = { "t1.txt" }, test_points = { "exists" }, accept_cmd = "test -f t1.txt" },
    { id = "T2", title = "Codex task", description = "d", complexity = "simple", depends_on = {}, owns = { "t2.txt" }, test_points = { "exists" }, accept_cmd = "test -f t2.txt" },
  })
  local hit = drive_until(ctx, function(s)
    return s.tasks.T1.waiting_human and s.tasks.T1.waiting_kind == "quota" and s.tasks.T2.status == "done"
  end, 40)
  assert_true(hit, "T1 waited on quota while T2 finished! T1=" .. tostring(ctx.st.tasks.T1.status) .. "/" .. tostring(ctx.st.tasks.T1.waiting_kind) .. " T2=" .. tostring(ctx.st.tasks.T2.status))
  assert_true(ctx.st.exhausted_profiles.agy_neon ~= nil, "agy_neon marked exhausted")

  -- Resolve via fallback to codex_sol
  ctx.st.tasks.T1.override = "codex_sol"
  ctx.st.tasks.T1.status = "pending"
  state.clear_waiting(ctx.st, "T1")
  state.save(ctx.rdir, ctx.st)
  local done = drive_until(ctx, function(s)
    return s.stage == "summary" and s.waiting_kind == "acceptance"
  end, 40)
  assert_true(done, "run completed after manual fallback")
  assert_eq(ctx.st.tasks.T1.status, "done", "T1 done")
  assert_true(#(ctx.st.tasks.T1.run_history or {}) >= 2, "run_history tracked fallback attempt")
end)

-- B. Auto fallback chain on quota exhaustion
test("Auto fallback switches profile on quota exhaustion without blocking", function()
  local fdir = make_fake_bin("B", [[#!/bin/sh
tool=$(basename "$0")
prompt="$*"
out_file=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then out_file="$arg"; fi
  prev="$arg"
done
case "$prompt" in
  *"Implementer"*)
    if [ "$tool" = "agy" ]; then
      echo "RESOURCE_EXHAUSTED quota exceeded" >&2
      exit 1
    fi
    echo "auto-fb-ok" > t1.txt
    echo '{"session_id":"s1","thread_id":"t1","conversation_id":"c1","result":"DONE","response":"DONE"}'
    ;;
  *"Independent Reviewer"*)
    json='{"verdict":"pass","summary":"ok","test_coverage_ok":true,"findings":[]}'
    [ -n "$out_file" ] && printf '%s\n' "$json" > "$out_file"
    printf '%s\n' "$json"
    ;;
  *"Aggregator"*)
    printf '# Summary B\n'
    ;;
esac
]])
  local cfg = make_cfg("B", fdir, { auto_fallback_on_quota = true })
  local origin = make_repo("repoB")
  local sid = make_session("wf-gate-B", origin)
  local ctx = init_run(cfg, origin, "quota-auto", sid, {
    { id = "T1", title = "Auto fallback", description = "d", complexity = "complex", depends_on = {}, owns = { "t1.txt" }, test_points = { "exists" }, accept_cmd = "test -f t1.txt" },
  })
  local ok = drive_until(ctx, function(s) return s.stage == "summary" and s.waiting_kind == "acceptance" end, 40)
  assert_true(ok, "auto fallback finished")
  assert_eq(ctx.st.tasks.T1.coder_tool, "claude", "agy_neon fallback chain picks claude_opus first")
end)

-- C. CR freeze_dispatch blocks new task T2 while active T1 merges, then unfreeze finishes T2
test("CR freeze_dispatch lets active T1 finish while holding pending T2 until unfreeze", function()
  local fdir = make_fake_bin("C", std_fake_body())
  local cfg = make_cfg("C", fdir)
  local origin = make_repo("repoC")
  local sid = make_session("wf-gate-C", origin)
  local ctx = init_run(cfg, origin, "cr-freeze", sid, {
    { id = "T1", title = "First", description = "d", complexity = "simple", depends_on = {}, owns = { "t1.txt" }, test_points = { "exists" }, accept_cmd = "test -f t1.txt" },
    { id = "T2", title = "Second", description = "d", complexity = "simple", depends_on = { "T1" }, owns = { "t2.txt" }, test_points = { "exists" }, accept_cmd = "test -f t2.txt" },
  })
  -- Dispatch T1 only, then immediately submit CR freezing dispatch
  daemon.reconcile_once(ctx)
  assert_eq(ctx.st.tasks.T1.status, "working", "T1 dispatched")
  ctx.st.freeze_dispatch = true
  ctx.st.freeze_reason = "CR-001: adjust T2"
  ctx.st.spec_version = 2
  state.save(ctx.rdir, ctx.st)

  local t1_done = drive_until(ctx, function(s) return s.tasks.T1.status == "done" end, 40)
  assert_true(t1_done, "T1 still finished and merged while frozen")
  -- Tick a few extra times: T2 MUST stay pending!
  for _ = 1, 3 do
    daemon.reconcile_once(ctx)
    rex.sleep(0.2)
  end
  assert_eq(ctx.st.tasks.T2.status, "pending", "T2 held pending by freeze_dispatch")

  -- Unfreeze -> T2 runs to completion
  ctx.st.freeze_dispatch = false
  ctx.st.freeze_reason = nil
  state.save(ctx.rdir, ctx.st)
  local all_done = drive_until(ctx, function(s) return s.stage == "summary" and s.waiting_kind == "acceptance" end, 40)
  assert_true(all_done, "T2 completed after unfreeze")
  assert_eq(ctx.st.tasks.T2.status, "done", "T2 done")
end)

-- D. Thrashing breaker stops early at round 2 (< max_rounds=3)
test("Thrashing breaker trips early on repeated identical test error signature", function()
  local fdir = make_fake_bin("D", std_fake_body())
  local cfg = make_cfg("D", fdir, { max_rounds = 3, thrash_repeat_limit = 2 })
  local origin = make_repo("repoD")
  local sid = make_session("wf-gate-D", origin)
  local ctx = init_run(cfg, origin, "thrash", sid, {
    { id = "T1", title = "Always failing", description = "d", complexity = "simple", depends_on = {}, owns = { "t1.txt" }, test_points = { "fails" }, accept_cmd = "sh -c 'echo FAIL AssertionError boom >&2; exit 1'" },
  })
  local stopped = drive_until(ctx, function(s) return s.tasks.T1.waiting_human end, 40)
  assert_true(stopped, "thrashing stopped task")
  assert_eq(ctx.st.tasks.T1.waiting_kind, "thrashing", "waiting_kind is thrashing")
  assert_eq(ctx.st.tasks.T1.round, 2, "tripped at round 2 instead of burning round 3")
end)

-- E. Merge conflict leaves markers -> coder resolves -> merge succeeds
test("Merge conflict triggers rework with conflict markers, coder resolves, then merges cleanly", function()
  local fdir = make_fake_bin("E", [[#!/bin/sh
prompt="$*"
out_file=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then out_file="$arg"; fi
  prev="$arg"
done
case "$prompt" in
  *"Implementer"*)
    brief=$(printf '%s' "$prompt" | sed -n 's/.*Read task brief `\([^`]*\)`.*/\1/p')
    if [ -n "$brief" ] && [ -f "$brief" ] && grep -q "Merge conflict in" "$brief"; then
      printf 'resolved-line1\nline2\n' > shared.txt
    elif printf '%s' "$prompt" | grep -q "/tasks/T1/"; then
      printf 't1-line1\nline2\n' > shared.txt
    fi
    echo '{"session_id":"s1","thread_id":"t1","conversation_id":"c1","result":"DONE","response":"DONE"}'
    ;;
  *"Independent Reviewer"*)
    json='{"verdict":"pass","summary":"ok","test_coverage_ok":true,"findings":[]}'
    [ -n "$out_file" ] && printf '%s\n' "$json" > "$out_file"
    printf '%s\n' "$json"
    ;;
  *"Aggregator"*)
    printf '# Summary E\n'
    ;;
esac
]])
  local cfg = make_cfg("E", fdir)
  local origin = make_repo("repoE", "printf 'base-line1\\nline2\\n' > shared.txt")
  local sid = make_session("wf-gate-E", origin)
  local ctx = init_run(cfg, origin, "conflict-loop", sid, {
    { id = "T1", title = "Edit shared", description = "d", complexity = "simple", depends_on = {}, owns = { "shared.txt" }, test_points = { "no conflict" }, accept_cmd = "test -f shared.txt" },
  })
  -- Dispatch T1, then advance demand branch behind T1's back with a conflicting edit!
  daemon.reconcile_once(ctx)
  local r = rex.exec({ "sh", "-c", "printf 'demand-line1\\nline2\\n' > shared.txt && git add shared.txt && git commit -m advance" }, { cwd = ctx.st.clone_dir })
  assert_true(r and r.ok, "advance demand branch")

  local done = drive_until(ctx, function(s) return s.stage == "summary" and s.waiting_kind == "acceptance" end, 50)
  assert_true(done, "conflict resolved and run finished! state=" .. state.format_status(ctx.st))
  assert_true((ctx.st.tasks.T1.round or 0) >= 2, "took >= 2 rounds (conflict rework)")
  local final_shared = util.read_file(util.join_path(ctx.st.clone_dir, "shared.txt")) or ""
  assert_true(final_shared:find("resolved%-line1") ~= nil, "resolved content merged onto demand branch")
end)

-- F. Rebase clean + merged test failure keeps demand branch clean until fixed
test("Rebase merge-test failure triggers rework and never advances demand branch red", function()
  local fdir = make_fake_bin("F", [[#!/bin/sh
prompt="$*"
out_file=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then out_file="$arg"; fi
  prev="$arg"
done
case "$prompt" in
  *"Implementer"*)
    brief=$(printf '%s' "$prompt" | sed -n 's/.*Read task brief `\([^`]*\)`.*/\1/p')
    if [ -n "$brief" ] && [ -f "$brief" ] && grep -q "Merged test failed" "$brief"; then
      echo "fixed-compat" > compat.txt
    else
      echo "t1-initial" > t1.txt
    fi
    echo '{"session_id":"s1","thread_id":"t1","conversation_id":"c1","result":"DONE","response":"DONE"}'
    ;;
  *"Independent Reviewer"*)
    json='{"verdict":"pass","summary":"ok","test_coverage_ok":true,"findings":[]}'
    [ -n "$out_file" ] && printf '%s\n' "$json" > "$out_file"
    printf '%s\n' "$json"
    ;;
  *"Aggregator"*)
    printf '# Summary F\n'
    ;;
esac
]])
  local cfg = make_cfg("F", fdir)
  local origin = make_repo("repoF")
  local sid = make_session("wf-gate-F", origin)
  -- Project test requires compat.txt only when guard.txt exists!
  local pdir = state.project_cache_dir(cfg, "repoF")
  util.mkdir_p(pdir)
  util.write_file(util.join_path(pdir, "project.toml"), 'test_cmd = "sh -c \'if test -f guard.txt; then test -f compat.txt; fi\'"\n')

  local ctx = init_run(cfg, origin, "merge-retest", sid, {
    { id = "T1", title = "Add t1", description = "d", complexity = "simple", depends_on = {}, owns = { "t1.txt", "compat.txt" }, test_points = { "t1" }, accept_cmd = "test -f t1.txt" },
  })
  daemon.reconcile_once(ctx)
  -- Move demand branch with guard.txt (disjoint file -> clean rebase, but merge-test fails!)
  local r = rex.exec({ "sh", "-c", "echo on > guard.txt && git add guard.txt && git commit -m guard" }, { cwd = ctx.st.clone_dir })
  assert_true(r and r.ok, "add guard.txt on demand branch")

  local done = drive_until(ctx, function(s) return s.stage == "summary" and s.waiting_kind == "acceptance" end, 50)
  assert_true(done, "merge-retest rework succeeded! state=" .. state.format_status(ctx.st))
  assert_true((ctx.st.tasks.T1.round or 0) >= 2, "took >= 2 rounds after merge-test failure")
  assert_true(util.file_exists(util.join_path(ctx.st.clone_dir, "compat.txt")), "compat.txt merged after retest passed")
end)

-- G. Scope drift + lockfile detection + budget gate + crash recovery
test("Scope drift, lockfile flag, budget gate, and crash recovery (stale lock + vanished block)", function()
  local fdir = make_fake_bin("G", [[#!/bin/sh
prompt="$*"
out_file=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then out_file="$arg"; fi
  prev="$arg"
done
case "$prompt" in
  *"Implementer"*)
    echo "ok" > t1.txt
    echo "oops" > stray.txt
    echo "{}" > package-lock.json
    echo '{"session_id":"s1","thread_id":"t1","conversation_id":"c1","result":"DONE","response":"DONE"}'
    ;;
  *"Independent Reviewer"*)
    json='{"verdict":"pass","summary":"ok","test_coverage_ok":true,"findings":[]}'
    [ -n "$out_file" ] && printf '%s\n' "$json" > "$out_file"
    printf '%s\n' "$json"
    ;;
  *"Aggregator"*)
    printf '# Summary G\n'
    ;;
esac
]])
  local cfg = make_cfg("G", fdir)
  local origin = make_repo("repoG")
  local sid = make_session("wf-gate-G", origin)
  local ctx = init_run(cfg, origin, "drift-crash", sid, {
    { id = "T1", title = "Drift test", description = "d", complexity = "simple", depends_on = {}, owns = { "t1.txt" }, test_points = { "ok" }, accept_cmd = "test -f t1.txt" },
  })
  -- Simulate stale dead lockfile + vanished block before daemon starts
  util.write_json(state.lock_path(ctx.rdir), { pid = 999999, started_at = "2020-01-01T00:00:00Z" })
  assert_true(state.acquire_lock(ctx.rdir), "stale PID lock reclaimed")
  state.release_lock(ctx.rdir)

  ctx.st.active_runs["stale:1"] = {
    run_key = "stale:1",
    task_id = "T1",
    role = "code_simple",
    phase = "code",
    round = 1,
    profile_name = "codex_sol",
    tool = "codex",
    block_id = "block:00000000-0000-0000-0000-000000000000",
    meta_path = util.join_path(ctx.rdir, "does-not-exist.json"),
    started_epoch = os.time() - 10,
  }
  ctx.st.tasks.T1.round = 1
  ctx.st.tasks.T1.status = "working"
  state.save(ctx.rdir, ctx.st)
  daemon.reconcile_once(ctx)
  -- Vanished block should be marked interrupted and retried (round 2)
  assert_eq(ctx.st.tasks.T1.run_history[1].status, "interrupted", "vanished block recorded interrupted")

  local done = drive_until(ctx, function(s) return s.stage == "summary" and s.waiting_kind == "acceptance" end, 50)
  assert_true(done, "recovered and finished! state=" .. state.format_status(ctx.st))
  assert_true(ctx.st.tasks.T1.scope_drift and #ctx.st.tasks.T1.scope_drift >= 2, "scope_drift recorded stray + lockfile")
  assert_eq(ctx.st.tasks.T1.touches_lockfile, true, "lockfile modification flagged")

  -- Budget gate check
  local cfg_b = make_cfg("GB", fdir, { max_total_invocations = 0 })
  cfg_b.settings.max_total_invocations = 1
  local ctx_b = init_run(cfg_b, origin, "budget", sid, {
    { id = "T1", title = "Budget", description = "d", complexity = "simple", depends_on = {}, owns = { "t1.txt" }, test_points = { "ok" }, accept_cmd = "test -f t1.txt" },
  })
  ctx_b.st.total_invocations = 1
  state.save(ctx_b.rdir, ctx_b.st)
  daemon.reconcile_once(ctx_b)
  assert_eq(ctx_b.st.waiting_kind, "budget", "budget gate halted dispatch")
end)

-- H. Live background wf_daemon event loop + real OSC 7501 program_status check + clean exit on push-back
test("Live background wf_daemon reacts to real events, records OSC 7501, exits cleanly on done", function()
  local fdir = make_fake_bin("H", std_fake_body())
  local cfg = make_cfg("H", fdir)
  local origin = make_repo("repoH")
  local sid = make_session("wf-gate-H", origin)
  local ctx = init_run(cfg, origin, "live-daemon", sid, {
    { id = "T1", title = "Live T1", description = "d", complexity = "simple", depends_on = {}, owns = { "t1.txt" }, test_points = { "ok" }, accept_cmd = "test -f t1.txt" },
  })
  -- Write a temporary models.toml pointing to fake binaries so subprocess `rex do lua/main.lua cmd=daemon` uses it!
  local tmp_repo = make_repo_cfg("H", cfg)

  local daemon_log = util.join_path(ctx.rdir, "daemon.log")
  local h = assert(rex.exec.start({
    "sh", "-c",
    'exec rex do -s "$1" "$2" cmd=daemon repo_root="$3" run_dir="$4" >> "$5" 2>&1',
    "live-daemon",
    sid,
    util.join_path(tmp_repo, "lua", "main.lua"),
    tmp_repo,
    ctx.rdir,
    daemon_log,
  }))
  local ok_track_h, track_h_err = H.track_pid(tracked_pids, h.pid, "test H live-daemon", { expect_cmd = ctx.rdir })
  assert_true(ok_track_h, "test H failed to track live-daemon pid=" .. tostring(h.pid) .. ": " .. tostring(track_h_err))

  local reached = false
  local saw_osc7501 = false
  for _ = 1, 60 do
    local fresh = state.load(ctx.rdir)
    if fresh and fresh.tasks.T1 and fresh.tasks.T1.last_block_id and not saw_osc7501 then
      local recs = rexc.program_status(fresh.tasks.T1.last_block_id, sid)
      if recs and #recs > 0 then saw_osc7501 = true end
    end
    if fresh and fresh.stage == "summary" and fresh.waiting_kind == "acceptance" then
      reached = true
      break
    end
    rex.sleep(0.5)
  end
  assert_true(reached, "live daemon reached summary/acceptance! log=" .. (util.read_file(daemon_log) or ""))
  assert_true(saw_osc7501, "verified live OSC 7501 program_status records reported in Rex pane")

  -- Push back and mark done -> daemon must exit cleanly and remove daemon.lock
  assert(git.push_back_to_origin(ctx.st.clone_dir, ctx.st.branch))
  local done_st = state.load(ctx.rdir)
  done_st.stage = "done"
  state.clear_waiting(done_st)
  state.save(ctx.rdir, done_st)

  local dr = h:wait(10)
  if dr ~= nil and dr.timed_out ~= true then
    H.untrack_pid(tracked_pids, h.pid)
  end
  assert_true(dr ~= nil and dr.ok, "live daemon exited cleanly with code 0 after stage=done")
  assert_eq(util.file_exists(state.lock_path(ctx.rdir)), false, "daemon.lock released on clean exit")
end)

-- I. Real bin/wf CLI round-trip (new -> load-plan -> approve-plan -> status -> ready -> override -> cr -> resolve -> push-back)
test("CLI bin/wf round-trip exercises all core subcommands and commits spec+plan", function()
  local origin = make_repo("repoCLI-" .. run_tag)
  local origin_project = util.basename(origin)
  local fdir_i = make_fake_bin("I", std_fake_body())
  local cfg_i = make_cfg("I", fdir_i)
  local cli_cache = cfg_i.settings.cache_root
  local tmp_repo = make_repo_cfg("I", cfg_i)

  local wf_bin = util.join_path(tmp_repo, "bin", "wf")
  local function wf(args_tbl)
    local r = rex.exec({ "rex", "do", util.join_path(tmp_repo, "lua", "main.lua"), "--args", rex.json.encode(args_tbl) }, { timeout = 20 })
    assert_true(r and r.ok, "wf failed (" .. tostring(args_tbl.cmd) .. "): " .. tostring(r and (r.stderr .. r.stdout)))
    return rex.json.decode(util.trim(r.stdout))
  end

  local function wf_new(args_tbl, label)
    local meta = expected_new_meta(cfg_i, args_tbl)
    return run_guarded_wf(tmp_repo, args_tbl, {
      label = label or ("CLI new " .. tostring(args_tbl.work)),
      expected_workspace_label = meta.workspace_label,
      run_dir = meta.run_dir,
      expect_new_session = true,
      timeout = 20,
    })
  end

  local created = wf_new({ cmd = "new", repo_root = tmp_repo, repo = origin, work = "cli-demo", goal = "Test CLI", skip_discuss = true }, "CLI new cli-demo")
  assert_true(created and created.session_id and created.run_dir, "new returned session_id & run_dir")
  assert_eq(created.cloned, false, "clone deferred until approve-plan")
  assert_eq(created.clone_dir, nil, "clone_dir is nil during discuss")
  assert_eq(created.workspace_label, "cli-demo · " .. origin_project, "workspace label leads with <work>")
  assert_true(util.starts_with(created.spec_path, created.run_dir), "spec stored in run cache dir during discuss")

  -- Verify session created via rexc.create_session has initial window!
  local bl = rexc.list_blocks(created.session_id)
  assert_true(bl and #bl >= 1, "rexc.create_session created initial_windows block")

  local plan_path = util.join_path(tmp, "cli-plan.json")
  util.write_json(plan_path, {
    summary = "cli plan",
    tasks = {
      { id = "T1", title = "CLI T1", description = "d", complexity = "simple", depends_on = {}, owns = { "a.txt" }, test_points = { "ok" }, accept_cmd = "true" },
    },
  })
  local lp = wf({ cmd = "load-plan", repo_root = tmp_repo, run_dir = created.run_dir, plan_path = plan_path })
  assert_eq(lp.task_count, 1, "load-plan loaded 1 task")

  local ap = wf({ cmd = "approve-plan", repo_root = tmp_repo, run_dir = created.run_dir })
  assert_eq(ap.stage, "dispatch", "approve-plan moved to dispatch")
  assert_true(ap.clone_dir and util.file_exists(util.join_path(ap.clone_dir, ".git")), "approve-plan materialized local clone")
  -- Confirm both 01-spec.md and 02-plan.json copied and committed into demand branch!
  local ls_docs = rex.exec({ "git", "ls-tree", "-r", "--name-only", created.branch }, { cwd = ap.clone_dir })
  assert_true(ls_docs.stdout:find("01%-spec%.md") ~= nil, "01-spec.md committed")
  assert_true(ls_docs.stdout:find("02%-plan%.json") ~= nil, "02-plan.json committed")

  local ov = wf({ cmd = "override", repo_root = tmp_repo, run_dir = created.run_dir, role = "code_simple", profile = "agy_neon" })
  assert_eq(ov.overrides.code_simple, "agy_neon", "override applied")

  local cr = wf({ cmd = "cr", repo_root = tmp_repo, run_dir = created.run_dir, reason = "Add edge case", impacted = "T1" })
  assert_eq(cr.cr_id, "CR-001", "CR-001 logged")
  assert_true(util.file_exists(cr.path), "CR markdown written")

  local rd = wf({ cmd = "ready", repo_root = tmp_repo, run_dir = created.run_dir })
  assert_eq(rd.freeze_dispatch, true, "CR froze dispatch")
  assert_eq(#rd.ready, 0, "no ready tasks while frozen")

  local uf = wf({ cmd = "resolve", repo_root = tmp_repo, run_dir = created.run_dir, action = "unfreeze" })
  assert_eq(uf.freeze_dispatch, false, "unfreeze cleared freeze")

  local rd2 = wf({ cmd = "ready", repo_root = tmp_repo, run_dir = created.run_dir })
  assert_eq(table.concat(rd2.ready, ","), "T1", "T1 ready after unfreeze")

  -- F063 / F018: prepare origin invariants (HEAD SHA, staged index, untracked file)
  local origin_branch_before = util.trim(rex.exec({ "git", "symbolic-ref", "--short", "HEAD" }, { cwd = origin }).stdout)
  local origin_head_before = util.trim(rex.exec({ "git", "rev-parse", "HEAD" }, { cwd = origin }).stdout)
  util.write_file(util.join_path(origin, "origin-staged.txt"), "staged-content-v1\n")
  local stage_r = rex.exec({ "git", "add", "origin-staged.txt" }, { cwd = origin })
  assert_true(stage_r and stage_r.ok, "staged test file in origin")
  local origin_cached_before = rex.exec({ "git", "diff", "--cached" }, { cwd = origin }).stdout
  local origin_untracked_path = util.join_path(origin, "origin-untracked.txt")
  util.write_file(origin_untracked_path, "keep-untracked-v1\n")

  -- Early push-back while T1 is still pending MUST be refused, leaving state, clone, and origin untouched!
  local st_before_early_pb = util.read_file(state.state_path(created.run_dir))
  local clone_head_before_early_pb = util.trim(rex.exec({ "git", "rev-parse", "HEAD" }, { cwd = ap.clone_dir }).stdout)
  local bad_pb_early = rex.exec({
    "rex", "do", util.join_path(tmp_repo, "lua", "main.lua"),
    "--args", rex.json.encode({ cmd = "push-back", repo_root = tmp_repo, run_dir = created.run_dir, skip_prompt = true }),
  }, { timeout = 15 })
  assert_eq(bad_pb_early.ok, false, "F063/F018: push-back MUST be refused before tasks complete")
  assert_eq(util.read_file(state.state_path(created.run_dir)), st_before_early_pb, "state.json unchanged after refused push-back")
  assert_eq(util.trim(rex.exec({ "git", "rev-parse", "HEAD" }, { cwd = ap.clone_dir }).stdout), clone_head_before_early_pb, "clone HEAD unchanged after refused push-back")
  local early_branch_chk = rex.exec({ "git", "rev-parse", "--verify", "refs/heads/" .. created.branch }, { cwd = origin })
  assert_eq(early_branch_chk.ok, false, "no branch created in origin after refused push-back")

  -- Now complete T1, commit task output + 03-summary.md in clone, and mark summary ready
  util.write_file(util.join_path(ap.clone_dir, "a.txt"), "cli-t1-done\n")
  local c_t1 = assert(git.commit_files_in_clone(ap.clone_dir, { "a.txt" }, "T1: CLI T1"))
  local sum_rel = util.join_path("docs", "cli-demo", "03-summary.md")
  local sum_abs = util.join_path(ap.clone_dir, sum_rel)
  local sum_cache = util.join_path(created.run_dir, "03-summary.md")
  util.atomic_write(sum_abs, "# CLI Demo Summary\n\nAll tasks completed. 未配置全量测试。\n")
  util.atomic_write(sum_cache, "# CLI Demo Summary\n\nAll tasks completed. 未配置全量测试。\n")
  assert(git.commit_files_in_clone(ap.clone_dir, { sum_rel }, "docs: add workflow acceptance summary"))
  local st_ready_pb = assert(state.load(created.run_dir))
  st_ready_pb.tasks.T1.status = "done"
  st_ready_pb.tasks.T1.round = 1
  st_ready_pb.tasks.T1.merged_sha = c_t1
  st_ready_pb.acceptance = {
    status = "not_configured",
    ok = true,
    configured = false,
    branch_sha = c_t1,
    at = util.now_iso(),
  }
  st_ready_pb.summary_path = sum_cache
  st_ready_pb.stage = "summary"
  assert(state.save(created.run_dir, st_ready_pb, { is_control = true }))

  local pb = wf({ cmd = "push-back", repo_root = tmp_repo, run_dir = created.run_dir, skip_prompt = true })
  assert_eq(pb.ok, true, "push-back succeeded after task completion and summary")
  local st_final = wf({ cmd = "status", repo_root = tmp_repo, run_dir = created.run_dir })
  assert_eq(st_final.state.stage, "done", "stage=done after push-back")
  assert_eq(st_final.state.pushed_back, true, "pushed_back=true after push-back")

  -- Idempotent repeat push-back still succeeds
  local pb_repeat = wf({ cmd = "push-back", repo_root = tmp_repo, run_dir = created.run_dir, skip_prompt = true })
  assert_eq(pb_repeat.ok, true, "repeat push-back on done run still succeeds")
  assert_eq(pb_repeat.already_pushed, true, "repeat push-back reports already_pushed")

  -- F063: Verify origin repo current branch, HEAD SHA, staged index, and untracked file content are completely untouched
  assert_eq(util.trim(rex.exec({ "git", "symbolic-ref", "--short", "HEAD" }, { cwd = origin }).stdout), origin_branch_before, "origin checked-out branch unchanged")
  assert_eq(util.trim(rex.exec({ "git", "rev-parse", "HEAD" }, { cwd = origin }).stdout), origin_head_before, "origin HEAD SHA unchanged")
  assert_eq(rex.exec({ "git", "diff", "--cached" }, { cwd = origin }).stdout, origin_cached_before, "origin staged index unchanged")
  assert_eq(util.read_file(origin_untracked_path), "keep-untracked-v1\n", "origin untracked file content unchanged")
  local delivered_chk = rex.exec({ "git", "rev-parse", "--verify", "refs/heads/" .. created.branch }, { cwd = origin })
  assert_true(delivered_chk and delivered_chk.ok, "delivered demand branch exists in origin")
  assert_true(util.file_exists(wf_bin), "wf binary present")

  -- Cleanup guards: refuse active run, allow clone-only cleanup then full cleanup while preserving origin repo & parent cache!
  local sib_cfg = util.join_path(cli_cache, origin_project, "project.toml")
  util.write_file(sib_cfg, 'base_branch = "main"\n')
  local c_clone = wf({ cmd = "cleanup", repo_root = tmp_repo, run_dir = created.run_dir, mode = "clone" })
  assert_eq(c_clone.ok, true, "cleanup clone mode succeeded")
  assert_eq(util.file_exists(ap.clone_dir), false, "clone dir deleted")
  assert_eq(util.file_exists(created.run_dir), true, "cache kept in clone mode")
  assert_eq(util.file_exists(origin), true, "origin repo preserved")

  local c_all = wf({ cmd = "cleanup", repo_root = tmp_repo, run_dir = created.run_dir, mode = "all" })
  assert_eq(c_all.ok, true, "cleanup all mode succeeded")
  assert_eq(util.file_exists(created.run_dir), false, "cache dir deleted in all mode")
  assert_eq(util.file_exists(sib_cfg), true, "project.toml preserved")

  -- Refuse cleanup on active (discuss) run
  local disc_active = wf_new({ cmd = "new", repo_root = tmp_repo, repo = origin, work = "active-no-clean", goal = "Active", skip_discuss = true }, "CLI new active-no-clean")
  local bad_cl = rex.exec({ "rex", "do", util.join_path(tmp_repo, "lua", "main.lua"), "--args", rex.json.encode({ cmd = "cleanup", repo_root = tmp_repo, run_dir = disc_active.run_dir }) }, { timeout = 10 })
  assert_eq(bad_cl.ok, false, "cleanup refuses active non-done run")

  -- Discard active run: clones, wipes clone + cache + dedicated workspace while keeping origin repo safe!
  local dplan = util.join_path(tmp, "discard-plan.json")
  util.write_json(dplan, {
    summary = "discard test",
    tasks = { { id = "T1", title = "D1", description = "d", complexity = "simple", depends_on = {}, owns = { "x.txt" }, test_points = { "ok" }, accept_cmd = "true" } },
  })
  wf({ cmd = "load-plan", repo_root = tmp_repo, run_dir = disc_active.run_dir, plan_path = dplan })
  local dap = wf({ cmd = "approve-plan", repo_root = tmp_repo, run_dir = disc_active.run_dir })
  assert_true(dap.clone_dir and util.file_exists(util.join_path(dap.clone_dir, ".git")), "discard test cloned")
  local ok_dis_own, dis_own_err = H.verify_owned_session(disc_active.session_id, pre_sessions)
  assert_true(ok_dis_own, "refused discard close_session on non-owned session: " .. tostring(dis_own_err))
  local dis = wf({ cmd = "discard", repo_root = tmp_repo, run_dir = disc_active.run_dir, close_session = true })
  assert_eq(dis.ok, true, "discard succeeded")
  assert_eq(dis.session_closed, true, "dedicated workspace closed")
  -- Verify session is genuinely gone from server session.list!
  local after_sessions = rexc.list_sessions()
  local still_there = false
  for _, s in ipairs((after_sessions and after_sessions.sessions) or {}) do
    if s.session_id == disc_active.session_id then still_there = true end
  end
  assert_eq(still_there, false, "discarded session genuinely destroyed on server")
  assert_eq(util.file_exists(dap.clone_dir), false, "discard deleted clone_dir")
  assert_eq(util.file_exists(disc_active.run_dir), false, "discard deleted run_dir")
  assert_eq(util.file_exists(origin), true, "discard left origin repo untouched")
  assert_eq(util.file_exists(sib_cfg), true, "discard preserved project.toml")

  -- Non-git directory: pure requirement discussion mode
  local nongit = util.join_path(tmp, "notes-only-" .. run_tag)
  util.mkdir_p(nongit)
  local disc = wf_new({ cmd = "new", repo_root = tmp_repo, repo = nongit, work = "idea-chat", goal = "Discuss architecture", skip_discuss = true }, "CLI new idea-chat")
  assert_eq(disc.is_git, false, "non-git dir creates discuss-only run")
  assert_eq(disc.origin_repo, nongit, "non-git dir stays in place without cloning")
  assert_true(util.file_exists(disc.spec_path), "spec written in run cache dir")
  assert_true(util.starts_with(disc.spec_path, disc.run_dir), "spec does not pollute non-git folder")
  local dst = wf({ cmd = "status", repo_root = tmp_repo, run_dir = disc.run_dir })
  assert_true(dst.formatted:find("%[discuss%-only%]") ~= nil, "status labels discuss-only")
  local bad_ap = rex.exec({ "rex", "do", util.join_path(tmp_repo, "lua", "main.lua"), "--args", rex.json.encode({ cmd = "approve-plan", repo_root = tmp_repo, run_dir = disc.run_dir }) }, { timeout = 10 })
  assert_eq(bad_ap.ok, false, "approve-plan refuses non-git discuss-only run")
  local bad_pb = rex.exec({ "rex", "do", util.join_path(tmp_repo, "lua", "main.lua"), "--args", rex.json.encode({ cmd = "push-back", repo_root = tmp_repo, run_dir = disc.run_dir }) }, { timeout = 10 })
  assert_eq(bad_pb.ok, false, "push-back refuses non-git discuss-only run")

  -- Empty workspace (no directory) & create_dir for new directory path
  local emp = wf_new({ cmd = "new", repo_root = tmp_repo, repo = "__empty__", work = "blank-idea-" .. run_tag, goal = "Pure brainstorm", skip_discuss = true }, "CLI new blank-idea")
  assert_eq(emp.is_git, false, "empty workspace is discuss-only")
  assert_true(util.file_exists(emp.spec_path), "empty workspace spec created")

  local new_dir = util.join_path(tmp, "created-empty-dir-" .. run_tag)
  local crd = wf_new({ cmd = "new", repo_root = tmp_repo, repo = new_dir, work = "fresh-dir", goal = "Fresh dir discuss", create_dir = true, skip_discuss = true }, "CLI new fresh-dir")
  assert_eq(crd.is_git, false, "created empty dir is discuss-only")
  assert_eq(crd.origin_repo, new_dir, "created empty dir used directly")
end)

-- J. Mid-flight Conductor handover: captures old Discuss memory/docs, closes old Discuss window,
--    cascades discuss+plan+triage+summary, and new Conductor immediately handles in-flight T1's triage & summary!
test("Mid-flight conductor handover transfers memory/docs and takes over in-flight worker triage & summary", function()
  local fdir = make_fake_bin("J", [[#!/bin/sh
tool=$(basename "$0")
prompt="$*"
out_file=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then out_file="$arg"; fi
  prev="$arg"
done
case "$prompt" in
  *"需求与讨论"*)
    # Interactive Discuss stand-in: wait 1.5s (so test proves old Discuss stays open BEFORE ACK!),
    # verify handoff file exists, write ACK file, then stay alive!
    ack_file=$(printf '%s\n' "$prompt" | sed -n 's/^交接确认文件: //p' | head -n 1)
    handoff_file=$(printf '%s\n' "$prompt" | sed -n 's/^交接包: //p' | head -n 1)
    sleep 1.5
    if [ -n "$handoff_file" ] && [ -f "$handoff_file" ] && [ -n "$ack_file" ]; then
      echo "ok: $tool handover confirmed" > "$ack_file"
    fi
    echo "DISCUSS_AGENT_STARTED tool=$tool"
    sleep 12
    exit 0
    ;;
  *"Implementer"*)
    # Sleep 2s so T1 is genuinely in-flight while we switch the conductor!
    sleep 2
    echo "t1-handover-ok" > t1.txt
    echo '{"session_id":"s1","thread_id":"t1","conversation_id":"c1","result":"DONE","response":"DONE"}'
    ;;
  *"Independent Reviewer"*)
    # Emit a minor finding so Review Triage MUST run after T1 finishes!
    json='{"verdict":"changes_requested","summary":"Minor check","test_coverage_ok":true,"findings":[{"id":"F1","severity":"nit","location":"t1.txt:1","issue":"style nit","suggestion":"ignore"}]}'
    [ -n "$out_file" ] && printf '%s\n' "$json" > "$out_file"
    printf '%s\n' "$json"
    ;;
  *"Review Triage"*)
    json='{"decision":"pass","summary":"Rejected by '"$tool"'","spec_change_reason":null,"items":[{"finding_id":"F1","action":"reject","reason":"Handled by new conductor '"$tool"'"}]}'
    if [ "$tool" = "agy" ]; then
      printf '{"conversation_id":"triage-agy-1","response":"%s"}\n' "$(printf '%s' "$json" | sed 's/"/\\"/g')"
    else
      printf '%s\n' "$json"
    fi
    ;;
  *"Aggregator"*)
    msg="# Summary by $tool\nHandover succeeded.\n"
    if [ "$tool" = "agy" ]; then
      printf '{"conversation_id":"sum-agy-1","response":"# Summary by agy\\nHandover succeeded.\\n"}\n'
    else
      printf '%b' "$msg"
    fi
    ;;
esac
]])

  local cfg = make_cfg("J", fdir)
  local origin = make_repo("repoJ-" .. run_tag)
  local sid = make_session("handover-test · " .. util.basename(origin), origin)

  -- Spawn an initial old-conductor Discuss pane containing prior conversation memory!
  local old_disc = assert(rexc.spawn_pane{
    session_id = sid,
    kind = "window",
    window_label = "handover-test : Discuss",
    label = "handover-test : discuss",
    focus = false,
    command = { "sh", "-c", "echo 'MEMORY_TOKEN: deduplicate RSS within 48h window'; sleep 15" },
    cwd = origin,
    keep_open = true,
  })
  rex.sleep(0.5)

  local ctx = init_run(cfg, origin, "handover-test", sid, {
    { id = "T1", title = "In-flight worker", description = "d", complexity = "simple", depends_on = {}, owns = { "t1.txt" }, test_points = { "exists" }, accept_cmd = "test -f t1.txt" },
  })
  ctx.st.discuss_block_id = old_disc.block_id
  ctx.st.overrides.discuss = "claude_opus"
  ctx.st.overrides.plan = "claude_opus"
  ctx.st.overrides.triage = "claude_opus"
  ctx.st.overrides.summary = "claude_opus"
  state.save(ctx.rdir, ctx.st)

  -- Prepare isolated repo config pointing to fake binaries for CLI `override`
  local tmp_repo = make_repo_cfg("J", cfg)

  -- 1. Dispatch T1 (now actively running in background for ~2s!)
  daemon.reconcile_once(ctx)
  assert_eq(ctx.st.tasks.T1.status, "working", "T1 is actively running in-flight")

  -- 2. Mid-flight: switch Conductor to agy_carbon!
  local ov_res = run_guarded_wf(tmp_repo, {
    cmd = "override",
    repo_root = tmp_repo,
    run_dir = ctx.rdir,
    role = "conductor",
    profile = "agy_carbon",
    focus_clients = false,
    ensure_daemon = false,
  }, {
    label = "test J conductor override",
    run_dir = ctx.rdir,
    expected_workspace_label = ctx.st.work .. " · " .. ctx.st.project,
    existing_session_id = sid,
    timeout = 20,
  })

  -- Assert unified cascade across ALL 4 conductor duties!
  assert_eq(ov_res.is_conductor_handover, true, "recognized as full conductor handover")
  assert_eq(ov_res.overrides.discuss, "agy_carbon", "discuss cascaded")
  assert_eq(ov_res.overrides.plan, "agy_carbon", "plan cascaded")
  assert_eq(ov_res.overrides.triage, "agy_carbon", "triage cascaded")
  assert_eq(ov_res.overrides.summary, "agy_carbon", "summary cascaded")

  -- Assert memory & context bundle captured, AND old Discuss block stays OPEN until ACK arrives!
  assert_true(ov_res.handoff_path and util.file_exists(ov_res.handoff_path), "conductor-handoff.md created")
  assert_eq(ov_res.pending_handover, true, "handover enters pending-ACK state")
  assert_true(ov_res.ack_path ~= nil, "ack_path assigned")
  local hdoc = util.read_file(ov_res.handoff_path) or ""
  assert_true(hdoc:find("MEMORY_TOKEN: deduplicate RSS within 48h window", 1, true) ~= nil, "captured old Discuss terminal memory!")
  assert_true(hdoc:find("T1", 1, true) ~= nil and hdoc:find("code_simple", 1, true) ~= nil, "handoff bundle lists in-flight worker T1!")
  assert_eq(rexc.block_exists(old_disc.block_id, sid), true, "old Discuss MUST remain open BEFORE new conductor writes ACK!")
  assert_eq(rexc.block_exists(ov_res.discuss_block_id, sid), true, "new Discuss block opened")

  -- Wait for fake new conductor to write ACK and watcher/daemon to confirm & close old Discuss!
  local ack_closed = false
  for _ = 1, 20 do
    local cur = state.load(ctx.rdir)
    if cur and not cur.pending_handover and not rexc.block_exists(old_disc.block_id, sid) then
      ack_closed = true
      break
    end
    rex.sleep(0.3)
  end
  assert_true(ack_closed, "old Discuss closed ONLY AFTER new conductor wrote ACK!")
  assert_true(util.file_exists(ov_res.ack_path), "ACK file written by new conductor")

  -- 3. Drive daemon to completion WITHOUT reloading ctx.st manually first (tests daemon's automatic control_seq sync!)
  local done = drive_until(ctx, function(s) return s.stage == "summary" and s.waiting_kind == "acceptance" end, 50)
  assert_true(done, "in-flight T1 finished and run reached acceptance under new conductor")

  -- Assert T1's completed review result was triaged by NEW conductor (agy_carbon), NOT old claude_opus!
  local t1_hist = ctx.st.tasks.T1.run_history or {}
  local triage_tool, triage_prof = nil, nil
  for _, h in ipairs(t1_hist) do
    if h.phase == "triage" then
      triage_tool = h.tool
      triage_prof = h.profile
    end
  end
  assert_eq(triage_prof, "agy_carbon", "in-flight T1 triage immediately handled by new conductor agy_carbon")
  assert_eq(triage_tool, "agy", "triage ran via agy")

  -- Assert summary was also generated by NEW conductor (agy_carbon)!
  local sum_text = util.read_file(ctx.st.summary_path or "") or ""
  assert_true(sum_text:find("Summary by agy", 1, true) ~= nil, "summary generated by new conductor agy: " .. sum_text)

  -- Assert live-feed.log recorded handover_confirmed + T1's review, triage, and merge completion
  local feed = util.read_file(ov_res.live_feed_path or "") or ""
  assert_true(feed:find("handover_confirmed", 1, true) ~= nil, "live-feed.log recorded handover_confirmed")
  assert_true(feed:find("review_done", 1, true) ~= nil and feed:find("triage_done", 1, true) ~= nil and feed:find("task_done", 1, true) ~= nil, "live-feed.log tracked in-flight worker completion")
end)

-- K. Failed Conductor handover rollback: if new conductor crashes before writing ACK, old Discuss stays open & overrides roll back!
test("Failed conductor handover keeps old Discuss window open and rolls back overrides when new conductor fails before ACK", function()
  local fdir = make_fake_bin("K", [[#!/bin/sh
echo "crash on boot before writing ACK" >&2
exit 1
]])
  local cfg = make_cfg("K", fdir)
  local origin = make_repo("repoK-" .. run_tag)
  local sid = make_session("rollback-test · " .. util.basename(origin), origin)

  local old_disc = assert(rexc.spawn_pane{
    session_id = sid,
    kind = "window",
    window_label = "rollback-test : Discuss",
    label = "rollback-test : discuss",
    focus = false,
    command = { "sh", "-c", "echo 'OLD_CONDUCTOR_ALIVE'; sleep 20" },
    cwd = origin,
    keep_open = true,
  })
  rex.sleep(0.3)

  local ctx = init_run(cfg, origin, "rollback-test", sid, {
    { id = "T1", title = "Dummy", description = "d", complexity = "simple", depends_on = {}, owns = { "t1.txt" }, test_points = { "ok" }, accept_cmd = "true" },
  })
  ctx.st.discuss_block_id = old_disc.block_id
  ctx.st.discuss_window_id = old_disc.window_id
  ctx.st.overrides.discuss = "claude_opus"
  ctx.st.overrides.triage = "claude_opus"
  state.save(ctx.rdir, ctx.st, { is_control = true })

  local tmp_repo = make_repo_cfg("K", cfg)

  run_guarded_wf(tmp_repo, {
    cmd = "override",
    repo_root = tmp_repo,
    run_dir = ctx.rdir,
    role = "conductor",
    profile = "agy_carbon",
    focus_clients = false,
    ensure_daemon = false,
  }, {
    label = "test K conductor override",
    run_dir = ctx.rdir,
    expected_workspace_label = ctx.st.work .. " · " .. ctx.st.project,
    existing_session_id = sid,
    timeout = 20,
  })

  -- Watcher detects crashed new conductor (no ACK) -> rolls back overrides & keeps old Discuss alive!
  local rolled_back = false
  for _ = 1, 20 do
    local cur = state.load(ctx.rdir)
    if cur and not cur.pending_handover and cur.overrides.discuss == "claude_opus" then
      rolled_back = true
      break
    end
    rex.sleep(0.3)
  end
  assert_true(rolled_back, "failed handover rolled back overrides to claude_opus")
  assert_eq(rexc.block_exists(old_disc.block_id, sid), true, "old Discuss block preserved alive after failed handover!")
end)

-- L. Conductor quota outage while workers are healthy: soft-stops project, lets active workers finish & park reports,
--    LOCKS conductor switching, and drains queued subtasks cleanly once conductor quota recovers!
test("Conductor quota exhaustion drains healthy workers, locks conductor switch, and resumes on recovery", function()
  local quota_flag = util.join_path(tmp, "claude-conductor-quota-block")
  util.write_file(quota_flag, "1")
  local fdir = make_fake_bin("L", string.format([====[#!/bin/sh
tool=$(basename "$0")
prompt="$*"
out_file=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then out_file="$arg"; fi
  prev="$arg"
done
case "$prompt" in
  *"Implementer"*)
    if printf '%%s' "$prompt" | grep -q "/tasks/T1/"; then
      echo "t1-done" > t1.txt
    elif printf '%%s' "$prompt" | grep -q "/tasks/T2/"; then
      sleep 1.5
      echo "t2-done" > t2.txt
    elif printf '%%s' "$prompt" | grep -q "/tasks/T3/"; then
      echo "t3-done" > t3.txt
    fi
    echo '{"session_id":"s1","thread_id":"t1","conversation_id":"c1","result":"DONE","response":"DONE"}'
    ;;
  *"Independent Reviewer"*)
    json='{"verdict":"changes_requested","summary":"Minor nit","test_coverage_ok":true,"findings":[{"id":"F1","severity":"nit","location":"x:1","issue":"nit","suggestion":"ignore"}]}'
    [ -n "$out_file" ] && printf '%%s\n' "$json" > "$out_file"
    printf '%%s\n' "$json"
    ;;
  *"Review Triage"*)
    if [ "$tool" = "agy" ] && [ -f "%s" ]; then
      echo "Quota exhausted. Try again at 2026-12-30 15:00." >&2
      exit 1
    fi
    printf '%%s\n' '{"decision":"pass","summary":"ok","spec_change_reason":null,"items":[{"finding_id":"F1","action":"reject","reason":"nit"}]}'
    ;;
  *"Aggregator"*)
    if [ "$tool" = "agy" ] && [ -f "%s" ]; then
      echo "Quota exhausted. Try again at 2026-12-30 15:00." >&2
      exit 1
    fi
    printf '# Summary L\nRecovered cleanly.\n'
    ;;
esac
]====], quota_flag, quota_flag))

  local cfg = make_cfg("L", fdir)
  local origin = make_repo("repoL-" .. run_tag)
  local sid = make_session("conductor-quota · " .. util.basename(origin), origin)
  local ctx = init_run(cfg, origin, "conductor-quota", sid, {
    { id = "T1", title = "Fast worker", description = "d", complexity = "simple", depends_on = {}, owns = { "t1.txt" }, test_points = { "ok" }, accept_cmd = "test -f t1.txt" },
    { id = "T2", title = "Slow healthy worker", description = "d", complexity = "complex", depends_on = {}, owns = { "t2.txt" }, test_points = { "ok" }, accept_cmd = "test -f t2.txt" },
    { id = "T3", title = "Downstream task", description = "d", complexity = "simple", depends_on = { "T1" }, owns = { "t3.txt" }, test_points = { "ok" }, accept_cmd = "test -f t3.txt" },
  })

  -- Drive until T1 hits conductor quota AND T2 drains cleanly into awaiting_conductor!
  local drained = drive_until(ctx, function(s)
    return s.conductor_paused == true
      and s.tasks.T1.status == "awaiting_conductor"
      and s.tasks.T2.status == "awaiting_conductor"
  end, 45)
  assert_true(drained, "conductor paused and healthy T2 drained into awaiting_conductor! state=" .. state.format_status(ctx.st))
  assert_eq(ctx.st.waiting_kind, "conductor_quota", "waiting_kind is conductor_quota")
  assert_eq(ctx.st.freeze_dispatch, true, "dispatch frozen")
  assert_eq(ctx.st.tasks.T3.status, "pending", "T3 not dispatched while paused")
  assert_true(#(ctx.st.pending_conductor_reports or {}) == 2, "both T1 and T2 reports queued for conductor")

  -- Prepare CLI config to test hard lock on conductor switch + resume_conductor
  local tmp_repo = make_repo_cfg("L", cfg)

  -- Attempt to switch conductor while paused -> MUST BE REFUSED!
  local bad_sw = run_guarded_wf(tmp_repo, {
    cmd = "override",
    repo_root = tmp_repo,
    run_dir = ctx.rdir,
    role = "conductor",
    profile = "agy_carbon",
  }, {
    label = "test L locked conductor override",
    run_dir = ctx.rdir,
    expected_workspace_label = ctx.st.work .. " · " .. ctx.st.project,
    existing_session_id = sid,
    timeout = 10,
    expect_failure = true,
    parse_json = false,
  })
  assert_eq(bad_sw and bad_sw.ok, false, "conductor switching MUST be locked during conductor_paused!")
  assert_true(((bad_sw and bad_sw.stderr or "") .. (bad_sw and bad_sw.stdout or "")):find("switching is locked", 1, true) ~= nil, "lock error message clear")

  -- Simulate conductor quota recovery -> resume_conductor generates recovery-report.md and finishes T1, T2, T3, summary!
  os.remove(quota_flag)
  local r_res = rex.exec({
    "rex", "do", util.join_path(tmp_repo, "lua", "main.lua"),
    "--args", rex.json.encode({
      cmd = "resolve",
      repo_root = tmp_repo,
      run_dir = ctx.rdir,
      action = "resume_conductor",
      ensure_daemon = false,
    }),
  }, { timeout = 15 })
  assert_true(r_res and r_res.ok, "resume_conductor succeeded: " .. tostring(r_res and (r_res.stderr .. r_res.stdout)))
  local res_obj = assert(rex.json.decode(util.trim(r_res.stdout)))
  assert_true(res_obj.recovery_report and util.file_exists(res_obj.recovery_report), "recovery-report.md written")
  local rep_md = util.read_file(res_obj.recovery_report) or ""
  assert_true(rep_md:find("T1", 1, true) ~= nil and rep_md:find("T2", 1, true) ~= nil, "recovery report lists both T1 and T2")

  local all_done = drive_until(ctx, function(s) return s.stage == "summary" and s.waiting_kind == "acceptance" end, 50)
  assert_true(all_done, "after conductor recovery, queued T1/T2 triaged & merged, T3 ran & merged, summary completed!")
  assert_eq(ctx.st.tasks.T1.status, "done", "T1 done")
  assert_eq(ctx.st.tasks.T2.status, "done", "T2 done")
  assert_eq(ctx.st.tasks.T3.status, "done", "T3 done")
end)

-- M. Full ZERO-INTERVENTION unattended end-to-end pipeline:
--    `wf new` -> `wf start` (auto headless `plan` + dirty-origin tolerant clone + background `wf_daemon`)
--    -> parallel T1||T2 + worker quota auto-fallback (0 round penalty!) + transient review crash self-heal
--    -> review/triage/rework -> rebase merge -> T3 -> summary -> automatic local push-back -> `stage == "done"` & lock released!
test("Zero-intervention unattended full pipeline runs from wf start all the way to stage=done & branch pushed back", function()
  local glitch_flag = util.join_path(tmp, "rev-glitch-once.flag")
  util.write_file(glitch_flag, "1")
  local fdir = make_fake_bin("M", string.format([[#!/bin/sh
tool=$(basename "$0")
out_file=""
prev=""
for a in "$@"; do
  [ "$prev" = "-o" ] && out_file="$a"
  prev="$a"
done
all="$*"
case "$all" in
  *"Decompose the work into an acyclic task DAG"*)
    json='{"summary":"Auto plan","tasks":[{"id":"T1","title":"Auto T1","description":"d1","complexity":"simple","complexity_reason":null,"depends_on":[],"owns":["t1.txt"],"test_points":["t1 exists"],"accept_cmd":"test -f t1.txt","profile":null},{"id":"T2","title":"Auto T2","description":"d2","complexity":"complex","complexity_reason":null,"depends_on":[],"owns":["t2.txt"],"test_points":["t2 exists"],"accept_cmd":"test -f t2.txt","profile":null},{"id":"T3","title":"Auto T3","description":"d3","complexity":"simple","complexity_reason":null,"depends_on":["T1","T2"],"owns":["t3.txt"],"test_points":["all 3 exist"],"accept_cmd":"test -f t1.txt && test -f t2.txt && test -f t3.txt","profile":null}]}'
    [ -n "$out_file" ] && printf '%%s\n' "$json" > "$out_file"
    printf '{"event":"result","result":{"conversation_id":"plan-sid","status":"SUCCESS","structured_output":%%s}}\n' "$json"
    exit 0
    ;;
  *"pre-dispatch review before workers are dispatched"*)
    json='{"verdict":"approve","summary":"Plan and complexity ratings look solid","task_assessments":[{"task_id":"T1","current_complexity":"simple","recommended_complexity":"simple","complexity_ok":true,"owns_ok":true,"accept_cmd_ok":true,"note":"ok"},{"task_id":"T2","current_complexity":"complex","recommended_complexity":"complex","complexity_ok":true,"owns_ok":true,"accept_cmd_ok":true,"note":"ok"},{"task_id":"T3","current_complexity":"simple","recommended_complexity":"simple","complexity_ok":true,"owns_ok":true,"accept_cmd_ok":true,"note":"ok"}],"findings":[]}'
    [ -n "$out_file" ] && printf '%%s\n' "$json" > "$out_file"
    printf '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"StructuredOutput","input":%%s}]}}\n{"duration_api_ms":50}\n' "$json"
    exit 0
    ;;
  *"Review task"*)
    if [ -f %q ]; then
      rm -f %q
      echo "transient network EOF during review" >&2
      exit 1
    fi
    json='{"verdict":"pass","summary":"clean","test_coverage_ok":true,"findings":[]}'
    [ -n "$out_file" ] && printf '%%s\n' "$json" > "$out_file"
    printf '%%s\n' "$json"
    exit 0
    ;;
  *"acceptance report"*)
    printf '# Unattended Summary\n\nAll 3 tasks delivered with zero human intervention.\n'
    exit 0
    ;;
  *)
    case "$all" in
      *"tasks/T1/task.md"*) echo "v1" > t1.txt ;;
      *"tasks/T2/task.md"*) echo "v2" > t2.txt ;;
      *"tasks/T3/task.md"*) echo "v3" > t3.txt ;;
    esac
    printf '{"event":"result","result":{"conversation_id":"c-auto","status":"SUCCESS","response":"ok"}}\n'
    exit 0
    ;;
esac
]], glitch_flag, glitch_flag))

  local origin = make_repo("repoAuto-" .. run_tag)
  local origin_head_m = util.trim(rex.exec({ "git", "rev-parse", "HEAD" }, { cwd = origin }).stdout)
  -- Also put an untracked scratch file in origin to verify unattended `wf start` warns instead of blocking!
  util.write_file(util.join_path(origin, "local-notes.tmp"), "scratch\n")

  local cfg_m = make_cfg("M", fdir, {
    auto_fallback_on_quota = true,
    auto_push_back_on_complete = true,
    force_auto_push_back = true,
  })
  local tmp_repo = make_repo_cfg("M", cfg_m)

  local function wf(args_tbl)
    local r = rex.exec({ "rex", "do", util.join_path(tmp_repo, "lua", "main.lua"), "--args", rex.json.encode(args_tbl) }, { timeout = 25 })
    assert_true(r and r.ok, "wf " .. tostring(args_tbl.cmd) .. " failed: " .. tostring(r and (r.stderr .. r.stdout)))
    return rex.json.decode(util.trim(r.stdout))
  end

  local new_args_m = { cmd = "new", repo_root = tmp_repo, repo = origin, work = "全自动测试", goal = "Unattended flow", skip_discuss = true }
  local meta_m = expected_new_meta(cfg_m, new_args_m)
  local created = run_guarded_wf(tmp_repo, new_args_m, {
    label = "test M 全自动测试",
    expected_workspace_label = meta_m.workspace_label,
    run_dir = meta_m.run_dir,
    expect_new_session = true,
    timeout = 25,
  })

  -- Independent zero-memory pre-dispatch review (`wf review-plan`) followed by user-approved `wf start`!
  local pr_res = wf({ cmd = "review-plan", repo_root = tmp_repo, run_dir = created.run_dir, open_board = false })
  assert_eq(pr_res.ok, true, "wf review-plan succeeded")
  assert_eq(pr_res.verdict, "approve", "plan_review approved")
  assert_eq(pr_res.profile, "claude_fable", "plan_review used claude_fable by default")
  assert_true(util.file_exists(pr_res.review_md_path), "02-plan-review.md generated")

  local started = wf({ cmd = "start", repo_root = tmp_repo, run_dir = created.run_dir, open_board = false })
  local started_daemon_pid = nil
  if started and started.daemon and started.daemon.started == true and started.daemon.pid then
    started_daemon_pid = started.daemon.pid
    local ok_track_m, track_m_err = H.track_pid(tracked_pids, started_daemon_pid, "test M unattended daemon", { expect_cmd = created.run_dir })
    assert_true(ok_track_m, "test M failed to track unattended daemon pid=" .. tostring(started_daemon_pid) .. ": " .. tostring(track_m_err))
  end
  assert_eq(started.ok, true, "wf start succeeded")
  assert_eq(#(started.task_order or {}), 3, "wf start auto-generated & loaded 3 tasks via headless plan role")

  local finished_done = false
  for _ = 1, 80 do
    local st_now = state.load(created.run_dir)
    local daemon_exited = (not started_daemon_pid) or (H.probe_pid_alive(started_daemon_pid) == "exited")
    if st_now and st_now.stage == "done" and not util.file_exists(state.lock_path(created.run_dir)) and daemon_exited then
      finished_done = true
      break
    end
    rex.sleep(0.4)
  end
  if started_daemon_pid and H.probe_pid_alive(started_daemon_pid) == "exited" then
    H.untrack_pid(tracked_pids, started_daemon_pid)
  end
  local final_st = assert(state.load(created.run_dir))
  assert_true(finished_done, "unattended run reached stage=done and daemon exited cleanly! stage=" .. tostring(final_st.stage) .. " waiting=" .. tostring(final_st.waiting_reason))
  assert_eq(final_st.pushed_back, true, "auto pushed back to local origin repo")
  assert_eq(final_st.tasks.T1.round, 1, "worker quota fallback did NOT burn an extra round on T1")
  assert_true(util.file_exists(util.join_path(created.run_dir, "03-summary.md")), "03-summary.md archived in run_dir")

  -- Verify branch `aiw/全自动测试` exists in origin repo with all 3 files + 03-summary.md while origin's checked-out main is untouched!
  local bchk = rex.exec({ "git", "ls-tree", "-r", "--name-only", "aiw/全自动测试" }, { cwd = origin })
  assert_true(bchk and bchk.ok, "aiw/全自动测试 branch delivered to origin repo")
  assert_true(bchk.stdout:find("t1%.txt") ~= nil and bchk.stdout:find("t2%.txt") ~= nil and bchk.stdout:find("t3%.txt") ~= nil, "all 3 task files merged")
  assert_true(bchk.stdout:find("03%-summary%.md") ~= nil, "03-summary.md committed on demand branch")
  assert_eq(util.trim(rex.exec({ "git", "rev-parse", "HEAD" }, { cwd = origin }).stdout), origin_head_m, "origin HEAD SHA untouched by unattended push-back")
  assert_eq(util.read_file(util.join_path(origin, "local-notes.tmp")), "scratch\n", "origin untracked file untouched by unattended push-back")
end)

-- N. Zero-Silent-Stop Guarantee:
--    1) Skipped dependency deadlock (`T2` skipped -> `T3` blocked) MUST NOT hang silently; auto-converts to `WAITING: blocked_dependency`!
--    2) Verified Conductor Wakeup MUST detect a swallowed first Enter (no reaction from Discuss TUI) and auto-retry Enter until the Conductor responds!
--    3) Orphaned mid-crash `verifying` task with empty `active_runs` MUST self-recover and finish!
test("Zero-silent-stop watchdog catches skipped-dep deadlocks, retries swallowed Discuss Enter until Conductor reacts, and recovers orphaned verifying tasks", function()
  local fdir = make_fake_bin("N", std_fake_body())
  local cfg = make_cfg("N", fdir, {
    force_notify_conductor = true,
    conductor_notify_retry_seconds = 1,
  })
  local origin = make_repo("repoNoSilent")
  local sid = make_session("wf-gate-N", origin)

  -- Spawn a mock interactive Discuss TUI that deliberately swallows the FIRST Enter (requires 2 lines before reacting & emitting OSC 7501!)
  local mock_tui = util.join_path(tmp, "mock-discuss-swallow.sh")
  local woke_flag = util.join_path(tmp, "conductor-woke.flag")
  util.write_file(mock_tui, string.format([=[#!/bin/sh
printf '\033]7501;state=done:id=d:app=mock:title=RGlzY3Vzcw==:msg=aWRsZQ==\033\'
IFS= read -r first_line
# Simulate TUI bracketed-paste swallowing the 1st Enter (stays idle at state=done!)
IFS= read -r second_enter
printf '\033]7501;state=working:id=d:app=mock:title=RGlzY3Vzcw==:msg=YXNraW5n\033\'
echo "指挥已收到汇报并主动询问用户：$first_line"
echo "ok" > %q
sleep 30
]=], woke_flag))
  rex.exec({ "chmod", "+x", mock_tui })

  local disc_pane = assert(rexc.spawn_pane{
    session_id = sid,
    kind = "window",
    window_label = "no-silent : Discuss",
    label = "no-silent : discuss",
    focus = false,
    command = { mock_tui },
    cwd = origin,
    keep_open = false,
  })
  rex.sleep(0.4)

  local ctx = init_run(cfg, origin, "no-silent", sid, {
    { id = "T1", title = "Orphaned T1", description = "d1", complexity = "simple", depends_on = {}, owns = { "t1.txt" }, test_points = { "ok" }, accept_cmd = "test -f t1.txt" },
    { id = "T2", title = "Skipped T2", description = "d2", complexity = "simple", depends_on = {}, owns = { "t2.txt" }, test_points = { "ok" }, accept_cmd = "test -f t2.txt" },
    { id = "T3", title = "Blocked T3", description = "d3", complexity = "simple", depends_on = { "T1", "T2" }, owns = { "t3.txt" }, test_points = { "ok" }, accept_cmd = "test -f t3.txt" },
  })
  ctx.st.discuss_block_id = disc_pane.block_id
  -- Simulate T1 orphaned mid-crash in `verifying` (with t1.txt already written in worktree) and T2 `skipped`!
  local wt1 = assert(git.ensure_worktree(ctx.st.clone_dir, ctx.st.clone_dir .. ".worktrees/1", "aiw/no-silent-T1", "aiw/no-silent"))
  util.write_file(util.join_path(wt1.worktree_dir, "t1.txt"), "recovered\n")
  ctx.st.tasks.T1.status = "verifying"
  ctx.st.tasks.T1.round = 1
  ctx.st.tasks.T1.worktree_slot = 1
  ctx.st.tasks.T1.worktree_dir = wt1.worktree_dir
  ctx.st.tasks.T1.task_branch = wt1.branch
  ctx.st.tasks.T1.base_sha = wt1.base_sha
  ctx.st.tasks.T2.status = "skipped"
  state.save(ctx.rdir, ctx.st)

  -- Drive reconcile ticks:
  --   1) Orphaned T1 MUST self-recover (`verifying` -> review -> merge -> `done`)!
  --   2) Once T1 is `done`, T3 is blocked by skipped T2 -> Zero-Silent-Stop Watchdog MUST set `waiting_kind == "blocked_dependency"`!
  --   3) Verified Conductor Wakeup sends attempt #1 (swallowed by mock_tui), detects zero reaction after 1s, retries Enter (#2), and confirms Conductor woke up!
  local confirmed_wakeup = false
  for _ = 1, 30 do
    local fresh = state.load(ctx.rdir)
    if fresh then ctx.st = fresh end
    daemon.reconcile_once(ctx)
    local after = state.load(ctx.rdir)
    if after
      and after.tasks.T1.status == "done"
      and after.waiting_human == true
      and after.waiting_kind == "blocked_dependency"
      and util.file_exists(woke_flag)
      and after.conductor_notify_state
      and after.conductor_notify_state.confirmed == true
    then
      confirmed_wakeup = true
      break
    end
    rex.sleep(0.5)
  end

  local final_st = assert(state.load(ctx.rdir))
  assert_eq(final_st.tasks.T1.status, "done", "orphaned verifying T1 self-recovered and merged!")
  assert_eq(final_st.waiting_human, true, "skipped-dep deadlock converted to explicit waiting_human")
  assert_eq(final_st.waiting_kind, "blocked_dependency", "waiting_kind is blocked_dependency")
  assert_true(util.file_exists(woke_flag), "mock Discuss Conductor woke up after swallowed-Enter auto-retry!")
  assert_true(confirmed_wakeup, "OSC 7501 wakeup confirmed by handoff verifier (attempts=" .. tostring(final_st.conductor_notify_state and final_st.conductor_notify_state.attempts) .. ")")
  assert_true((final_st.conductor_notify_state.attempts or 0) >= 2, "auto-retried after 1st swallowed Enter")
end)

-- O. Stale board auto-cleanup: starting a new task closes previous task's board pane in the same window/session,
--    while preserving another active task's board in a different tab of a shared session.
test("board.ensure_open closes previous task board panes and spawns a fresh board without disturbing active boards in other windows", function()
  local board = require("board")
  local fdir = make_fake_bin("O", std_fake_body())
  local cfg = make_cfg("O", fdir)
  local origin = make_repo("O-" .. run_tag)
  local sid = make_session("wf-gate-O-" .. run_tag, origin)

  local w1 = assert(rexc.spawn_pane{
    session_id = sid,
    kind = "window",
    window_label = "task1 : Discuss",
    label = "task1 : discuss",
    focus = false,
    command = { "sleep", "60" },
    cwd = origin,
    keep_open = false,
  })
  local w_other = assert(rexc.spawn_pane{
    session_id = sid,
    kind = "window",
    window_label = "other : Discuss",
    label = "other : discuss",
    focus = false,
    command = { "sleep", "60" },
    cwd = origin,
    keep_open = false,
  })

  local ctx1 = init_run(cfg, origin, "task1", sid, {
    { id = "T1", title = "Task 1", description = "d1", complexity = "simple", depends_on = {}, owns = { "a.txt" }, test_points = { "ok" }, accept_cmd = "true" },
  })
  ctx1.st.discuss_block_id = w1.block_id
  ctx1.st.discuss_window_id = w1.window_id
  ctx1.st.stage = "done"
  assert(state.save(ctx1.rdir, ctx1.st))

  local ctx_other = init_run(cfg, origin, "other", sid, {
    { id = "T1", title = "Other active task", description = "do", complexity = "simple", depends_on = {}, owns = { "o.txt" }, test_points = { "ok" }, accept_cmd = "true" },
  })
  ctx_other.st.discuss_block_id = w_other.block_id
  ctx_other.st.discuss_window_id = w_other.window_id
  ctx_other.st.stage = "working"
  -- Park `other` as frozen + waiting_human so its board stays alive as an active run
  -- without triggering board.watch's tick-3 daemon auto-resurrection watchdog.
  ctx_other.st.freeze_dispatch = true
  state.set_waiting(ctx_other.st, "manual", "parked for board preservation test", { "unfreeze" })
  assert(state.save(ctx_other.rdir, ctx_other.st))

  local tmp_repo_o, loaded_cfg_o = make_repo_cfg("O", cfg)
  assert_eq(loaded_cfg_o._repo_root, tmp_repo_o, "test O loaded_cfg_o._repo_root points to isolated tmp_repo_o")
  assert_eq(loaded_cfg_o.settings.board_auto_start_daemon, false, "test O board config disables daemon auto-start watchdog")
  local b1 = assert(board.ensure_open(loaded_cfg_o, tmp_repo_o, ctx1.rdir, ctx1.st, { restart = true }))
  local stale_summary = assert(rexc.spawn_pane{
    session_id = sid,
    kind = "detached",
    label = "task1 : summary",
    command = { "sleep", "60" },
    cwd = origin,
    keep_open = true,
  })
  local b_other = assert(board.ensure_open(loaded_cfg_o, tmp_repo_o, ctx_other.rdir, ctx_other.st, { restart = true }))
  assert_true(rexc.block_exists(b1.block_id, sid), "task1 board opened")
  assert_true(rexc.block_exists(stale_summary.block_id, sid), "task1 detached summary exists before task2 starts")
  assert_true(rexc.block_exists(b_other.block_id, sid), "other active board opened in separate window")

  -- Now start task2 in the SAME Discuss window as finished task1 via `wf new ... reuse_discuss=true`!
  ctx1.st.overrides.discuss = "agy_carbon"
  ctx1.st.overrides.triage = "agy_carbon"
  assert(state.save(ctx1.rdir, ctx1.st))

  local function wf_o(args_tbl)
    args_tbl.repo_root = tmp_repo_o
    local r = rex.exec({
      "rex", "do", util.join_path(tmp_repo_o, "lua", "main.lua"),
      "--args", rex.json.encode(args_tbl),
    }, { timeout = 20 })
    assert_true(r and r.ok, "wf_o " .. tostring(args_tbl.cmd) .. " failed: " .. tostring(r and (r.stderr .. "\n" .. r.stdout)))
    return rex.json.decode(util.trim(r.stdout))
  end

  local new_args_o = {
    cmd = "new",
    repo_root = tmp_repo_o,
    repo = origin,
    work = "task2",
    reuse_discuss = true,
    session_id = sid,
    discuss_block_id = w1.block_id,
  }
  local meta_o = expected_new_meta(loaded_cfg_o, new_args_o)
  local new_res = assert(run_guarded_wf(tmp_repo_o, new_args_o, {
    label = "test O reuse_discuss new",
    expected_workspace_label = meta_o.workspace_label,
    existing_session_id = sid,
    run_dir = meta_o.run_dir,
    expect_new_session = false,
    timeout = 20,
  }))
  assert_eq(new_res.discuss_block_id, w1.block_id, "reuse_discuss bound to existing Discuss block")
  local st2 = assert(state.load(new_res.run_dir))
  assert_eq(st2.overrides.discuss, "agy_carbon", "reuse_discuss inherited active conductor override")

  local b2 = assert(board.ensure_open(loaded_cfg_o, tmp_repo_o, new_res.run_dir, st2, { restart = true }))
  assert_true(b2.block_id and b2.block_id ~= b1.block_id, "task2 spawned a fresh board block")
  assert_true(type(b2.ratio) == "number" and b2.ratio >= 0.78, "0-task discuss board opens with compact split ratio (>=0.78), got " .. tostring(b2.ratio))
  assert_eq(rexc.block_exists(b1.block_id, sid), false, "previous task1 board pane auto-closed")
  assert_eq(rexc.block_exists(stale_summary.block_id, sid), false, "previous task1 detached summary block auto-closed")
  assert_true(rexc.block_exists(b2.block_id, sid), "new task2 board pane is alive")
  assert_true(rexc.block_exists(b_other.block_id, sid), "active other-window board preserved")

  -- Verify live split ratio in Rex session actually reflects compact board sizing and expands when tasks are loaded!
  local v_before = rexc.view(sid)
  local split_before = nil
  for _, win in ipairs((v_before and v_before.windows) or {}) do
    if win.window_id == w1.window_id then
      split_before = win.layers and win.layers[1] and win.layers[1].layout and win.layers[1].layout.split
    end
  end
  assert_true(split_before and split_before.ratio >= 0.78, "live Rex split ratio starts compact for 0-task discuss")

  -- Also verify subtask-level stale worker window cleanup when a new subtask/round starts
  local stale_worker = assert(rexc.spawn_pane{
    session_id = sid,
    kind = "window",
    window_label = "task2 : T1:code_simple",
    label = "task2 : T1:code_simple",
    focus = false,
    command = { "sleep", "60" },
    cwd = origin,
    keep_open = true,
  })
  assert_true(rexc.block_exists(stale_worker.block_id, sid), "simulated leftover subtask window exists")
  local cfg_close = util.deepcopy(loaded_cfg_o)
  assert_eq(cfg_close._repo_root, tmp_repo_o, "test O cfg_close._repo_root points to isolated tmp_repo_o")
  cfg_close.settings.auto_close_finished_workers = true
  cfg_close.settings.force_close_workers = true
  local plan2_path = util.join_path(new_res.run_dir, "02-plan.json")
  assert(util.write_json(plan2_path, {
    summary = "task2 plan",
    tasks = {
      {
        id = "T1",
        title = "Task 2 T1",
        description = "d2",
        complexity = "simple",
        complexity_reason = "simple",
        depends_on = {},
        owns = { "b.txt" },
        test_points = { "ok" },
        accept_cmd = "true",
      },
    },
  }, true))
  assert(wf_o({ cmd = "approve-plan", run_dir = new_res.run_dir, open_board = false }))
  local st2_exec = assert(state.load(new_res.run_dir))
  daemon.reconcile_once({ cfg = cfg_close, st = st2_exec, rdir = new_res.run_dir })
  -- Park task2 after worker-sweep check so b2 will not auto-resurrect a background daemon during teardown
  st2_exec.freeze_dispatch = true
  state.set_waiting(st2_exec, "manual", "parked after stale worker sweep verification", { "unfreeze" })
  assert(state.save(new_res.run_dir, st2_exec))
  assert_eq(rexc.block_exists(stale_worker.block_id, sid), false, "leftover subtask window auto-closed when new task started")
  assert_true(rexc.block_exists(w1.block_id, sid), "Discuss block preserved")
  assert_true(rexc.block_exists(b2.block_id, sid), "task2 board block preserved")

  -- Verify exact 1 board pane remains inside w1.window_id
  local blocks = rexc.list_blocks(sid) or {}
  local w1_boards = 0
  for _, blk in ipairs(blocks) do
    if blk.window_id == w1.window_id and util.ends_with(tostring(blk.label or ""), " : board") then
      w1_boards = w1_boards + 1
    end
  end
  assert_eq(w1_boards, 1, "exactly one board pane in shared Discuss window")

  -- Verify `wf list` hides completed (`done`) runs by default and shows them only with `include_done=true`
  local active_list = assert(wf_o({ cmd = "list" }))
  for _, item in ipairs(active_list.runs or {}) do
    assert_true(item.stage ~= "done" and item.stage ~= "aborted", "default wf list excludes done/aborted runs")
  end
  local full_list = assert(wf_o({ cmd = "list", include_done = true }))
  assert_true(#(full_list.runs or {}) > #(active_list.runs or {}), "include_done=true includes completed task1")

  -- Verify workspace recovery when a run's Rex session is closed (rexc.destroy_session -> `wf board open=true` / `wf reopen`)
  assert_true(H.verify_owned_session(sid, { protected = pre_sessions }), "verify test O session ownership before closing")
  assert_true(rexc.destroy_session(sid), "destroy owned test O session before reopen")
  local reopened = run_guarded_wf(tmp_repo_o, {
    cmd = "reopen",
    repo_root = tmp_repo_o,
    run_dir = new_res.run_dir,
  }, {
    label = "test O reopen",
    expect_new_session = true,
    expected_workspace_label = tostring(st2.work or "task2") .. " · " .. tostring(st2.project),
    run_dir = new_res.run_dir,
  })
  assert_true(reopened.reopened_session == true, "closed workspace automatically recreated on reopen")
  assert_true(reopened.session_id and reopened.session_id ~= sid, "new live session_id assigned")
  assert_true(reopened.board_block_id and rexc.block_exists(reopened.board_block_id, reopened.session_id), "board reopened in recovered workspace")
end)

-- P. Pre-dispatch zero-memory `plan_review` gate + strict no-auto-downgrade on quota:
--    1) Blocks `wf start` before `wf review-plan` runs (`require_plan_review = true`).
--    2) When `claude_fable` (`xhigh`) hits quota, `wf review-plan` DOES NOT downgrade/fallback automatically —
--       it halts immediately at `waiting_kind = "quota"`, preserves thinking effort, and notifies the Conductor -> User (`handoff/latest-gate.md`).
--    3) Only AFTER explicit human `fallback` / `override` approval to `claude_opus` (`xhigh`) does `plan_review` run,
--       enforcing `--no-session-persistence` & zero `--resume`/`--session-id` even when Conductor ALSO uses `claude_opus`.
--    4) Audits task difficulty (`complexity`) and re-syncs post-review `02-plan.json` edits + commits `02-plan-review.md` on `wf start`.
test("Pre-dispatch zero-memory plan_review halts on quota without auto-downgrade, notifies Conductor, and audits complexity", function()
  local args_log = util.join_path(tmp, "plan-review-args.log")
  local fdir = make_fake_bin("P", string.format([[#!/bin/sh
printf '%%s\n' "$*" >> %q
case "$*" in
  *"--model claude-fable-5-2"*)
    echo "Usage limit reached on claude-fable-5-2. Try again at 23:00." >&2
    exit 1
    ;;
  *"pre-dispatch review before workers are dispatched"*)
    json='{"verdict":"approve","summary":"T1 spans multi-module state locking; upgrade complexity to complex","task_assessments":[{"task_id":"T1","current_complexity":"simple","recommended_complexity":"complex","complexity_ok":false,"owns_ok":true,"accept_cmd_ok":true,"note":"Multi-module state machine change belongs on agy_neon"}],"findings":[{"id":"PR-1","severity":"major","category":"complexity","task_id":"T1","issue":"T1 rated simple but modifies concurrent state locking","suggestion":"Change T1 complexity from simple to complex"}]}'
    printf '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"StructuredOutput","input":%%s}]}}\n{"type":"result","subtype":"success","is_error":false,"duration_api_ms":42,"result":""}\n' "$json"
    exit 0
    ;;
  *)
    printf '{"event":"result","result":{"conversation_id":"c-p","status":"SUCCESS","response":"ok"}}\n'
    exit 0
    ;;
esac
]], args_log))

  local origin = make_repo("repoPlanRev-" .. run_tag)
  local cfg_p = make_cfg("P", fdir, {
    require_plan_review = true,
    session_mode = "new",
  })
  local tmp_repo_p = make_repo_cfg("P", cfg_p)

  local function wf_p(args_tbl, allow_fail)
    args_tbl.repo_root = tmp_repo_p
    if args_tbl.cmd == "new" then
      local meta = expected_new_meta(cfg_p, args_tbl)
      return run_guarded_wf(tmp_repo_p, args_tbl, {
        label = "test P wf new",
        expect_new_session = true,
        expected_workspace_label = meta.workspace_label,
        run_dir = meta.run_dir,
        timeout = 25,
      })
    end
    local r = rex.exec({ "rex", "do", util.join_path(tmp_repo_p, "lua", "main.lua"), "--args", rex.json.encode(args_tbl) }, { timeout = 25 })
    if allow_fail then return r end
    assert_true(r and r.ok, "wf_p " .. tostring(args_tbl.cmd) .. " failed: " .. tostring(r and (r.stderr .. "\n" .. r.stdout)))
    return rex.json.decode(util.trim(r.stdout))
  end

  -- Set Conductor (`discuss_profile`) to `claude_opus` (same model as backup `plan_review`!) to prove zero-memory isolation!
  local created = wf_p({ cmd = "new", repo = origin, work = "评审门禁测试", discuss_profile = "claude_opus", skip_discuss = true })

  local plan_p = util.join_path(created.run_dir, "02-plan.json")
  local plan_obj = {
    summary = "Initial plan before review",
    tasks = {
      {
        id = "T1",
        title = "Concurrent lock refactor",
        description = "Refactor state locks",
        complexity = "simple",
        complexity_reason = "initial guess",
        depends_on = {},
        owns = { "a.txt" },
        test_points = { "ok" },
        accept_cmd = "true",
        profile = nil,
      },
    },
  }
  assert(util.write_json(plan_p, plan_obj, true))

  -- 1. Premature `wf start` MUST be blocked before `wf review-plan` runs!
  local premature = wf_p({ cmd = "start", run_dir = created.run_dir, start_daemon = false, open_board = false }, true)
  assert_eq(premature.ok, false, "wf start MUST refuse before plan_review has run")
  assert_true((premature.stderr .. premature.stdout):find("plan review required", 1, true) ~= nil, "clear plan review gate error")

  -- 2. Run `wf review-plan`: claude_fable hits quota -> MUST HALT immediately without auto-downgrade!
  local quota_halt = wf_p({ cmd = "review-plan", run_dir = created.run_dir, open_board = false }, true)
  assert_eq(quota_halt.ok, false, "plan_review halts immediately when claude_fable quota is exhausted")
  local st_halted = assert(state.load(created.run_dir))
  assert_eq(st_halted.waiting_human, true, "waiting_human set on plan_review quota halt")
  assert_eq(st_halted.waiting_kind, "quota", "waiting_kind is quota")
  assert_eq(st_halted.waiting_role, "plan_review", "waiting_role recorded as plan_review")
  assert_true(st_halted.exhausted_profiles.claude_fable ~= nil, "claude_fable marked exhausted")
  assert_true(util.file_exists(util.join_path(created.run_dir, "handoff", "latest-gate.md")), "Conductor gate brief written to notify user")
  local logged_before_override = util.read_file(args_log) or ""
  assert_true(logged_before_override:find("--model claude-fable-5-2 --effort xhigh", 1, true) ~= nil, "invoked claude_fable xhigh")
  assert_eq(logged_before_override:find("claude-opus-5-6", 1, true), nil, "MUST NOT auto-downgrade to claude_opus without user approval!")

  -- 3. User explicitly approves switching `plan_review` to `claude_opus` (`xhigh`) -> re-run `wf review-plan`!
  wf_p({ cmd = "resolve", run_dir = created.run_dir, action = "fallback", profile = "claude_opus" })
  local rev = wf_p({ cmd = "review-plan", run_dir = created.run_dir, open_board = false })
  assert_eq(rev.ok, true, "review-plan succeeded after explicit user-approved switch")
  assert_eq(rev.profile, "claude_opus", "used user-approved claude_opus")
  assert_eq(rev.verdict, "revise", "complexity mismatch downgraded verdict to revise")
  assert_eq(rev.complexity_mismatch_count, 1, "1 complexity mismatch reported")

  local logged_cli = util.read_file(args_log) or ""
  assert_true(logged_cli:find("--model claude-opus-5-6 --effort xhigh", 1, true) ~= nil, "kept xhigh effort on claude_opus")
  assert_true(logged_cli:find("--no-session-persistence", 1, true) ~= nil, "enforced --no-session-persistence zero-memory flag")
  assert_eq(logged_cli:find("--session-id", 1, true), nil, "zero --session-id passed to plan_review")
  assert_eq(logged_cli:find("--resume", 1, true), nil, "zero --resume passed to plan_review")

  local st_after_rev = assert(state.load(created.run_dir))
  assert_eq(st_after_rev.stage, "plan_reviewed", "stage is plan_reviewed awaiting user decision")
  assert_eq(st_after_rev.waiting_kind, "plan_approval", "waiting_kind is plan_approval")

  -- 4. User reviews report + agrees to upgrade T1 complexity to `complex` and start!
  plan_obj.tasks[1].complexity = "complex"
  plan_obj.tasks[1].complexity_reason = "upgraded per plan_review PR-1"
  assert(util.write_json(plan_p, plan_obj, true))

  local started = wf_p({ cmd = "start", run_dir = created.run_dir, start_daemon = false, open_board = false })
  assert_eq(started.ok, true, "wf start succeeded after plan_review")
  local st_started = assert(state.load(created.run_dir))
  assert_eq(st_started.tasks.T1.complexity, "complex", "updated complexity synced into state before dispatch")

  local ls_clone = rex.exec({ "git", "ls-tree", "-r", "--name-only", created.branch }, { cwd = started.clone_dir })
  assert_true(ls_clone.stdout:find("02%-plan%-review%.md") ~= nil, "02-plan-review.md archived in demand branch")
end)

-- Cleanup all temp sessions (with ownership guard + attach + verification), stop tracked background PIDs,
-- verify no lingering daemon.lock files remain, and ONLY remove temp dirs once sessions, PIDs, and locks are all verified clean.
local clean_sess_ok, sess_errs = H.cleanup_sessions(temp_sessions, rexc, { protected = pre_sessions })
local all_sess_errs = {}
for _, e in ipairs(session_audit_errs) do all_sess_errs[#all_sess_errs + 1] = e end
for _, e in ipairs(sess_errs) do all_sess_errs[#all_sess_errs + 1] = e end
local all_sess_ok = clean_sess_ok and (#session_audit_errs == 0)
if not all_sess_ok then
  H.record_failure("cleanup: sessions", table.concat(all_sess_errs, "; "))
end
local clean_pids_ok, pid_errs = H.stop_tracked_pids(tracked_pids)
if not clean_pids_ok then
  H.record_failure("cleanup: tracked background pids", table.concat(pid_errs, "; "))
end
local locks_ok, lock_list, alive_lock_pids, lock_info = H.check_no_lingering_locks(tmp)
if not locks_ok then
  H.record_failure("cleanup: daemon locks", "lingering/unverified locks: " .. table.concat(lock_list, "; "))
end
local clean_tmp_ok, tmp_errs = H.cleanup_tmpdirs_if_safe({
  root_dir = tmp,
  sessions_ok = all_sess_ok,
  session_errs = all_sess_errs,
  pids_ok = clean_pids_ok,
  pid_errs = pid_errs,
  lock_info = lock_info,
  lock_list = lock_list,
  alive_lock_pids = alive_lock_pids,
})
if not clean_tmp_ok then
  H.record_failure("cleanup: tmpdirs", table.concat(tmp_errs, "; "))
end

local summary = H.summary()
print(string.format("\nGATES E2E SUMMARY: %d passed, %d failed", summary.passed, summary.failed))
if summary.failed > 0 then
  error("Gate E2E failures:\n- " .. table.concat(summary.errors, "\n- "), 0)
end
return { passed = summary.passed, failed = summary.failed }
