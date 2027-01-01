-- Comprehensive unit + integration + E2E test suite for oh-my-aiworkflow v2.
-- Run with: rex do tests/run_tests.lua

local script_path = debug.getinfo(1, "S").source
if script_path:sub(1, 1) == "@" then script_path = script_path:sub(2) end
local tests_dir = script_path:match("^(.*)/[^/]+$") or "."
local REPO_ROOT = tests_dir:match("^(.*)/[^/]+$") or tests_dir

package.path = REPO_ROOT .. "/lua/?.lua;" .. REPO_ROOT .. "/tests/lib/?.lua;" .. package.path

local H = require("harness")
local util = require("util")
local config = require("config")
local state = require("state")
local dag = require("dag")
local git = require("git")
local agent = require("agent")
local verify = require("verify")
local board = require("board")
local stream_view = require("stream_view")
local rexc = require("rex_compat")

local function capture_live_session_set()
  local ok, res = pcall(rexc.list_sessions)
  if not ok or type(res) ~= "table" or type(res.sessions) ~= "table" then
    return nil
  end
  local map = {}
  for _, s in ipairs(res.sessions) do
    if type(s) == "table" and type(s.session_id) == "string" and s.session_id ~= "" then
      map[s.session_id] = tostring(s.label or "")
    end
  end
  return map
end

local live_sessions_before = capture_live_session_set()

if rex.args and rex.args.only then
  H.set_filter(rex.args.only)
end

local test = H.test
local assert_eq = H.assert_eq
local assert_true = H.assert_true

local tmp_root = H.tmpdir("wf-v2-tests")

local cfg, cerr = config.load_models(REPO_ROOT)
assert_true(cfg ~= nil, "load_models failed: " .. tostring(cerr))

-- 1. Config & TOML parsing
test("config loads and validates models.toml", function()
  assert_eq(cfg.settings.max_parallel_tasks, 3, "max_parallel_tasks")
  assert_true(cfg.profiles.claude_fable ~= nil, "claude_fable profile missing")
  assert_eq(cfg.profiles.claude_fable.model, "claude-fable-5-2", "claude_fable model")
  assert_eq(cfg.profiles.claude_fable.effort, "xhigh", "claude_fable effort")
  assert_true(cfg.profiles.claude_opus ~= nil, "claude_opus profile missing")
  assert_true(cfg.profiles.agy_carbon ~= nil, "agy_carbon profile missing")
  assert_true(cfg.profiles.agy_neon ~= nil, "agy_neon profile missing")
  assert_true(cfg.profiles.codex_sol ~= nil, "codex_sol profile missing")
  assert_true(cfg.profiles.codex_astra ~= nil, "codex_astra profile missing")
  assert_eq(cfg.roles.discuss.profile, "agy_carbon", "conductor discuss default is agy_carbon")
  assert_eq(cfg.roles.discuss.fallback[1], "claude_opus", "conductor discuss #1 backup is claude_opus")
  assert_eq(cfg.roles.plan.profile, "agy_carbon", "conductor plan default is agy_carbon")
  assert_eq(cfg.roles.triage.profile, "agy_carbon", "conductor triage default is agy_carbon")
  assert_eq(cfg.roles.summary.profile, "agy_carbon", "conductor summary default is agy_carbon")
  assert_eq(cfg.roles.plan_review.profile, "claude_fable", "plan_review default is claude_fable")
  assert_eq(cfg.roles.plan_review.fallback[1], "claude_opus", "plan_review #1 backup is claude_opus")
  assert_eq(cfg.roles.plan_review.fresh_session, true, "plan_review enforces fresh_session")
  assert_eq(cfg.roles.code_complex.profile, "agy_neon", "code_complex default")
  assert_eq(cfg.roles.code_simple.profile, "codex_sol", "code_simple default")
  assert_eq(cfg.roles.review.profile, "codex_astra", "review default")
  assert_true(#cfg.settings.lockfile_patterns >= 5, "lockfile_patterns")
end)

-- 2. TOML multiline arrays & escaped strings
test("config TOML parses multiline arrays and inline comments", function()
  local parsed, err = config.parse_toml([[
# header comment
[a.b]
name = "hello # not comment"
items = [
  "one", # comment
  'two',
]
flag = true
num = 42
]])
  assert_true(parsed ~= nil, tostring(err))
  assert_eq(parsed.a.b.name, "hello # not comment", "hash inside string")
  assert_eq(#parsed.a.b.items, 2, "items len")
  assert_eq(parsed.a.b.items[1], "one", "item 1")
  assert_eq(parsed.a.b.items[2], "two", "item 2")
  assert_eq(parsed.a.b.flag, true, "bool")
  assert_eq(parsed.a.b.num, 42, "num")
end)

-- 3. Pure Lua 5.1 FNV-1a & error signature normalization
test("util error_signature normalizes volatile timestamps/hex/durations", function()
  local s1 = util.error_signature("2026-12-29T10:00:01Z FAIL AssertionError at 0xdeadbeef took 12.3ms")
  local s2 = util.error_signature("2026-12-29T10:05:99Z FAIL AssertionError at 0x12345678 took 98.7ms")
  assert_eq(s1, s2, "normalized error signatures must match")
  local s3 = util.error_signature("FAIL SyntaxError unexpected token")
  assert_true(s1 ~= s3, "different errors must produce different signatures")
end)

-- 4. DAG validation (valid, cycle, unknown dep, missing owns)
test("dag validates acyclic plan and rejects cycles/bad fields", function()
  local good = {
    summary = "ok",
    tasks = {
      { id = "T1", title = "A", description = "d", complexity = "simple", depends_on = {}, owns = { "src/a.lua" }, test_points = { "works" }, accept_cmd = "true" },
      { id = "T2", title = "B", description = "d", complexity = "complex", depends_on = { "T1" }, owns = { "src/b.lua" }, test_points = { "works" }, accept_cmd = "true" },
    },
  }
  local ok, errs = dag.validate_plan(good)
  assert_true(ok, "expected valid: " .. table.concat(errs or {}, "; "))

  local cyclic = util.deepcopy(good)
  cyclic.tasks[1].depends_on = { "T2" }
  local ok2 = dag.validate_plan(cyclic)
  assert_eq(ok2, false, "cycle should be rejected")

  local missing_owns = util.deepcopy(good)
  missing_owns.tasks[1].owns = {}
  local ok3 = dag.validate_plan(missing_owns)
  assert_eq(ok3, false, "missing owns should be rejected")
end)

-- 5. DAG ready() concurrency, owns overlap, freeze, lockfile serialization
test("dag ready_tasks respects deps, owns overlap, order, lockfiles, and freeze", function()
  local st = state.new_state{ project = "p", work = "w", origin_repo = "/r", clone_dir = "/c" }
  st.task_order = { "T1", "T2", "T3", "T4", "T5" }
  st.tasks = {
    T1 = { id = "T1", status = "pending", depends_on = {}, owns = { "src/api/" } },
    T2 = { id = "T2", status = "pending", depends_on = {}, owns = { "src/ui/" } },
    T3 = { id = "T3", status = "pending", depends_on = {}, owns = { "src/api/auth.lua" } }, -- overlaps T1
    T4 = { id = "T4", status = "pending", depends_on = { "T1" }, owns = { "tests/" } },
    T5 = { id = "T5", status = "pending", depends_on = {}, owns = { "package-lock.json" } }, -- lockfile: solo
  }
  local r = dag.ready_tasks(st, cfg)
  assert_eq(table.concat(r, ","), "T1,T2", "T1 and T2 parallel; T3 overlaps T1; T4 waits T1; T5 lockfile waits solo")

  -- When T1/T2/T3/T4 are done, T5 runs solo
  st.tasks.T1.status = "done"
  st.tasks.T2.status = "done"
  st.tasks.T3.status = "done"
  st.tasks.T4.status = "done"
  local r2 = dag.ready_tasks(st, cfg)
  assert_eq(table.concat(r2, ","), "T5", "T5 runs solo when nothing active")

  -- Active lockfile blocks everything else
  st.tasks.T5.status = "working"
  st.tasks.T6 = { id = "T6", status = "pending", depends_on = {}, owns = { "docs/" } }
  st.task_order[#st.task_order + 1] = "T6"
  assert_eq(#dag.ready_tasks(st, cfg), 0, "active lockfile task blocks peers")

  -- Freeze stops new dispatches
  st.tasks.T5.status = "done"
  st.freeze_dispatch = true
  assert_eq(#dag.ready_tasks(st, cfg), 0, "freeze_dispatch stops new tasks")
end)

-- 6. CR impact classification
test("dag classify_cr_impact classifies completed, active, pending, downstream", function()
  local st = state.new_state{ project = "p", work = "w", origin_repo = "/r", clone_dir = "/c" }
  st.task_order = { "T1", "T2", "T3", "T4" }
  st.tasks = {
    T1 = { id = "T1", status = "done", depends_on = {} },
    T2 = { id = "T2", status = "working", depends_on = { "T1" } },
    T3 = { id = "T3", status = "pending", depends_on = { "T1" } },
    T4 = { id = "T4", status = "pending", depends_on = { "T3" } },
  }
  local imp = dag.classify_cr_impact(st, { "T1", "T2", "T3" })
  assert_eq(table.concat(imp.completed_affected, ","), "T1", "completed")
  assert_eq(table.concat(imp.active_affected, ","), "T2", "active")
  assert_eq(table.concat(imp.pending_affected, ","), "T3", "pending")
  assert_eq(table.concat(imp.downstream, ","), "T4", "downstream")
end)

-- 7. Dynamic profile override, fallback chain, quota matcher & exact CLI flags
test("agent supports dynamic role switching, fallback, quota detection, and verified CLI flags", function()
  local st = state.new_state{ project = "p", work = "w", origin_repo = "/r", clone_dir = "/c" }
  local p0 = agent.resolve_profile(cfg, st, "code_complex")
  assert_eq(p0.name, "agy_neon", "default complex coder")

  -- Run-level override switches complex coder to codex_sol
  st.overrides.code_complex = "codex_sol"
  local p1 = agent.resolve_profile(cfg, st, "code_complex")
  assert_eq(p1.name, "codex_sol", "run override")

  -- Mark codex_sol exhausted -> default strict policy (`auto_fallback_on_quota = false`) HALTS without silent downgrade!
  st.exhausted_profiles.codex_sol = { at = "now" }
  local p2_strict, p2_err = agent.resolve_profile(cfg, st, "code_complex")
  assert_eq(p2_strict, nil, "default strict quota policy refuses silent fallback/downgrade")
  assert_true(tostring(p2_err):find("halted without automatic downgrade", 1, true) ~= nil, "strict quota halt message")

  -- Only when `allow_fallback = true` (opt-in) does resolve_profile walk down the fallback chain
  local p2 = agent.resolve_profile(cfg, st, "code_complex", nil, { allow_fallback = true })
  assert_eq(p2.name, "agy_neon", "opt-in fallback skips exhausted profile")

  -- Quota detection
  local qhit, _, retry = agent.check_quota_text(cfg, "codex", "You've hit your usage limit. Try again at 2026-12-30 09:00.")
  assert_eq(qhit, true, "codex quota matched")
  assert_true(retry and retry:find("2026%-12%-30") ~= nil, "retry_after parsed")

  -- Verified CLI flag shapes:
  local c_argv = agent.build_headless_cmd(cfg, cfg.profiles.claude_opus, "plan", {
    cwd = "/tmp/wt", add_dirs = { "/tmp/cache" }, prompt = "hello",
  })
  assert_eq(c_argv[#c_argv - 1], "--", "claude must terminate variadic --add-dir with --")
  assert_eq(c_argv[#c_argv], "hello", "claude prompt after --")

  -- Zero-memory isolation when Conductor & Plan Reviewer share the EXACT SAME Claude model:
  local pr_argv, _, pr_sid = agent.build_headless_cmd(cfg, cfg.profiles.claude_fable, "plan_review", {
    cwd = "/tmp/wt",
    add_dirs = { "/tmp/cache" },
    prompt = "audit plan",
    session_id = "conductor-shared-sid-MUST-BE-STRIPPED",
  })
  assert_eq(pr_sid, nil, "plan_review must strip caller session_id for zero-memory isolation")
  assert_true(util.contains(pr_argv, "--no-session-persistence"), "claude plan_review passes --no-session-persistence")
  assert_eq(util.contains(pr_argv, "--session-id"), false, "claude plan_review omits --session-id")
  assert_eq(util.contains(pr_argv, "--resume"), false, "claude plan_review omits --resume")

  local a_argv = agent.build_headless_cmd(cfg, cfg.profiles.agy_neon, "code_complex", {
    cwd = "/tmp/wt", add_dirs = { "/tmp/cache" }, prompt = "do work",
  })
  assert_eq(a_argv[#a_argv], "-p=do work", "agy must use -p=<prompt>")

  local x_argv = agent.build_headless_cmd(cfg, cfg.profiles.codex_sol, "code_simple", {
    cwd = "/tmp/wt", add_dirs = { "/tmp/cache" }, prompt = "do simple", output_file = "/tmp/out.txt",
  })
  assert_eq(x_argv[2], "exec", "codex uses exec")
  assert_true(util.contains(x_argv, "workspace-write"), "codex write sandbox")

  -- Output session ID parsing
  local parsed_x = agent.parse_output("codex", '{"type":"thread.started","thread_id":"thr-123"}\n{"type":"item.completed","item":{"type":"agent_message","text":"OK"}}\n{"type":"turn.completed"}')
  assert_eq(parsed_x.ok, true, "codex completed ok")
  assert_eq(parsed_x.session_id, "thr-123", "codex thread_id parsed")
  assert_eq(parsed_x.text, "OK", "codex agent_message parsed")
  local parsed_a = agent.parse_output("agy", '{"conversation_id":"conv-99","response":"DONE"}')
  assert_eq(parsed_a.ok, true, "agy single-object ok")
  assert_eq(parsed_a.session_id, "conv-99", "agy conversation_id parsed")
  assert_eq(parsed_a.text, "DONE", "agy response parsed")

  -- Escalate resume commands
  local r_claude = agent.build_interactive_cmd(cfg.profiles.claude_opus, { cwd = "/tmp/wt", resume_session_id = "sid-1" })
  assert_true(util.contains(r_claude, "--resume"), "claude escalate uses --resume")
  local r_codex = agent.build_interactive_cmd(cfg.profiles.codex_sol, { cwd = "/tmp/wt", resume_session_id = "thr-1" })
  assert_true(util.contains(r_codex, "--include-non-interactive"), "codex escalate includes non-interactive")
  local r_agy = agent.build_interactive_cmd(cfg.profiles.agy_neon, { cwd = "/tmp/wt", resume_session_id = "conv-1" })
  assert_true(util.contains(r_agy, "--conversation"), "agy escalate uses --conversation")
end)

-- 8. Thrashing breaker & triage decision recomputation
test("verify thrashing breaker and triage decision guard", function()
  local task = { id = "T1" }
  local t1 = verify.record_failure_and_check_thrash(task, "sigA", cfg)
  assert_eq(t1, false, "first hit does not trip")
  local t2, rep = verify.record_failure_and_check_thrash(task, "sigA", cfg)
  assert_eq(t2, true, "second identical sig trips breaker")
  assert_eq(rep, 2, "repeat count")

  local review_for_triage = {
    verdict = "changes_requested",
    summary = "found real bug",
    test_coverage_ok = true,
    findings = {
      { id = "F1", severity = "major", location = "src/a.lua:10", issue = "real bug", suggestion = "fix it" },
    },
  }
  local td, terr = verify.parse_triage('{"decision":"pass","summary":"bad summary","spec_change_reason":null,"items":[{"finding_id":"F1","action":"fix","reason":"real bug"}]}', review_for_triage)
  assert_true(td ~= nil, "triage valid: " .. tostring(terr))
  assert_eq(td.decision, "rework", "authoritative decision recomputed from items")

  -- Plan review guard: deterministically downgrades `approve` -> `revise` if any task has wrong complexity rating!
  local pr = verify.parse_plan_review({
    verdict = "approve",
    summary = "Looks okay",
    task_assessments = {
      {
        task_id = "T1",
        current_complexity = "simple",
        recommended_complexity = "complex",
        complexity_ok = false,
        owns_ok = true,
        accept_cmd_ok = true,
        note = "Touches 4 modules; needs complex coder agy_neon",
      },
    },
    findings = {},
  })
  assert_eq(pr.verdict, "revise", "complexity mismatch forces plan_review verdict=revise")
  assert_eq(pr.complexity_mismatch_count, 1, "complexity_mismatch_count tracked")
end)

-- 9. Git worktree lifecycle: preflight, clone, parallel worktrees, FF merge, rebase+retest, conflict+backup, push-back
test("git full worktree merge lifecycle (ff, rebase, conflict, push-back)", function()
  local origin = util.join_path(tmp_root, "origin-repo")
  local clone_dir = util.join_path(tmp_root, "clone-repo")
  util.mkdir_p(origin)
  local function sh(cwd, cmd)
    local r = rex.exec({ "sh", "-c", cmd }, { cwd = cwd })
    assert_true(r and r.ok, "shell failed: " .. cmd .. " -> " .. tostring(r and r.stderr))
    return r.stdout
  end
  sh(origin, "git init -b main && git config user.name wf && git config user.email wf@local && printf 'line1\nline2\n' > shared.txt && git add . && git commit -m init")

  local pre = git.preflight(origin)
  assert_true(pre.ok, "clean repo preflight ok")
  assert_eq(pre.base_branch, "main", "detected main")

  -- Dirty origin blocks preflight
  util.write_file(util.join_path(origin, "dirty.txt"), "wip")
  local pre_dirty = git.preflight(origin)
  assert_eq(pre_dirty.ok, false, "dirty repo flagged")
  os.remove(util.join_path(origin, "dirty.txt"))

  -- Clone locally and create 2 parallel worktrees
  local cloned = git.clone_local(origin, clone_dir, "main", "aiw/demo")
  assert_true(cloned and not cloned.reused, "cloned fresh")
  local wt1 = git.ensure_worktree(clone_dir, util.join_path(tmp_root, "wt1"), "aiw/demo-T1", "aiw/demo")
  local wt2 = git.ensure_worktree(clone_dir, util.join_path(tmp_root, "wt2"), "aiw/demo-T2", "aiw/demo")
  assert_true(wt1 and wt2, "created 2 worktrees")

  -- T1 edits file1.txt -> FF merge
  util.write_file(util.join_path(wt1.worktree_dir, "file1.txt"), "from T1\n")
  local c1 = git.commit_all(wt1.worktree_dir, "T1: add file1")
  assert_true(c1 and not c1.empty, "T1 committed")
  local pm1 = git.prepare_merge(clone_dir, wt1.worktree_dir, "aiw/demo", "aiw/demo-T1", wt1.base_sha, "T1")
  assert_eq(pm1.status, "ready_ff", "T1 should fast-forward")
  local adv1 = git.advance_demand_branch(clone_dir, "aiw/demo", pm1.demand_sha, pm1.task_sha)
  assert_true(adv1 ~= nil, "T1 ff merged")

  -- T2 edits file2.txt (demand moved, no conflict) -> needs_retest then advance
  util.write_file(util.join_path(wt2.worktree_dir, "file2.txt"), "from T2\n")
  local c2 = git.commit_all(wt2.worktree_dir, "T2: add file2")
  assert_true(c2 and not c2.empty, "T2 committed")
  local pm2 = git.prepare_merge(clone_dir, wt2.worktree_dir, "aiw/demo", "aiw/demo-T2", wt2.base_sha, "T2")
  assert_eq(pm2.status, "needs_retest", "T2 rebased cleanly and requires retest")
  local adv2 = git.advance_demand_branch(clone_dir, "aiw/demo", pm2.demand_sha, pm2.task_sha)
  assert_true(adv2 ~= nil, "T2 merged after retest")

  -- Conflict test: T3 and T4 edit same line of shared.txt
  local wt3 = git.ensure_worktree(clone_dir, util.join_path(tmp_root, "wt3"), "aiw/demo-T3", "aiw/demo")
  local wt4 = git.ensure_worktree(clone_dir, util.join_path(tmp_root, "wt4"), "aiw/demo-T4", "aiw/demo")
  util.write_file(util.join_path(wt3.worktree_dir, "shared.txt"), "T3-line1\nline2\n")
  git.commit_all(wt3.worktree_dir, "T3 edit")
  local pm3 = git.prepare_merge(clone_dir, wt3.worktree_dir, "aiw/demo", "aiw/demo-T3", wt3.base_sha, "T3")
  assert_eq(pm3.status, "ready_ff", "T3 ff")
  git.advance_demand_branch(clone_dir, "aiw/demo", pm3.demand_sha, pm3.task_sha)

  util.write_file(util.join_path(wt4.worktree_dir, "shared.txt"), "T4-line1\nline2\n")
  git.commit_all(wt4.worktree_dir, "T4 edit")
  local pm4 = git.prepare_merge(clone_dir, wt4.worktree_dir, "aiw/demo", "aiw/demo-T4", wt4.base_sha, "T4")
  assert_eq(pm4.status, "conflict", "T4 must report conflict")
  assert_true(pm4.backup_ref ~= nil, "backup ref created")
  assert_true(util.contains(pm4.conflicts, "shared.txt"), "shared.txt reported conflicted")
  local has_m = git.has_conflict_markers(wt4.worktree_dir, { "shared.txt" })
  assert_true(has_m, "conflict markers left in worktree for coder")

  -- Commit with conflict markers must be rejected!
  local bad_c, bad_err = git.commit_all(wt4.worktree_dir, "should fail")
  assert_eq(bad_c, nil, "commit with conflict markers must fail")
  assert_true(tostring(bad_err):find("conflict markers") ~= nil, "error mentions conflict markers")

  -- Push demand branch back to origin without disturbing origin's main
  local pushed = git.push_back_to_origin(clone_dir, "aiw/demo")
  assert_true(pushed, "push back succeeded")
  local branch_check = sh(origin, "git rev-parse --verify refs/heads/aiw/demo")
  assert_true(util.trim(branch_check) ~= "", "aiw/demo exists on origin repo")
  local head_branch = util.trim(sh(origin, "git symbolic-ref --short HEAD"))
  assert_eq(head_branch, "main", "origin HEAD untouched")
end)

-- 10. Scope drift detection & wf-wrap OSC 7501 + meta.json
test("wf-wrap writes atomic meta.json, tee log, and captures exit codes + timeout", function()
  local wrap = util.join_path(REPO_ROOT, "bin", "wf-wrap")
  local meta_ok = util.join_path(tmp_root, "meta-ok.json")
  local log_ok = util.join_path(tmp_root, "ok.log")
  local r1 = rex.exec({ wrap, "--role", "code_simple", "--task", "T1", "--title", "T1-code", "--meta", meta_ok, "--log", log_ok, "--timeout", "10", "--", "sh", "-c", "echo hi-wrap && exit 0" })
  assert_true(r1 and r1.ok, "wf-wrap ok run")
  assert_true(r1.stdout:find("7501;state=working", 1, true) ~= nil, "emits OSC 7501 working")
  assert_true(r1.stdout:find("7501;state=done", 1, true) ~= nil, "emits OSC 7501 done")
  local m1 = util.read_json(meta_ok)
  assert_eq(m1.status, "done", "meta status done")
  assert_eq(m1.exit_code, 0, "meta exit 0")
  assert_true((util.read_file(log_ok) or ""):find("hi-wrap", 1, true) ~= nil, "log captured stdout")

  local meta_fail = util.join_path(tmp_root, "meta-fail.json")
  local log_fail = util.join_path(tmp_root, "fail.log")
  local r2 = rex.exec({ wrap, "--role", "code_simple", "--task", "T1", "--meta", meta_fail, "--log", log_fail, "--", "sh", "-c", "echo boom >&2 && exit 7" })
  assert_eq(r2.code, 7, "preserves child exit code through tee")
  local m2 = util.read_json(meta_fail)
  assert_eq(m2.status, "error", "meta status error")
  assert_eq(m2.exit_code, 7, "meta exit 7")
  assert_true(r2.stdout:find("7501;state=error", 1, true) ~= nil, "emits OSC 7501 error")

  local meta_to = util.join_path(tmp_root, "meta-to.json")
  local r3 = rex.exec({ wrap, "--role", "code_simple", "--task", "T1", "--meta", meta_to, "--timeout", "1", "--", "sleep", "10" }, { timeout = 10 })
  assert_eq(r3.code, 124, "timeout returns 124")
  local m3 = util.read_json(meta_to)
  assert_eq(m3.status, "timeout", "meta status timeout")
  assert_eq(m3.timed_out, true, "meta timed_out true")
end)

-- 11. Scope drift check
test("git check_scope_drift flags out-of-scope and lockfile changes", function()
  local d = git.check_scope_drift({ "src/a.lua", "README.md", "package-lock.json" }, { "src/" }, cfg.settings.lockfile_patterns)
  assert_eq(d.ok, false, "drift detected")
  assert_eq(#d.outside, 2, "two outside files")
  assert_eq(d.lockfiles[1], "package-lock.json", "lockfile detected")
end)

-- 12. UTF-8 Chinese work name slugify + git branch ref validity + wf-wrap OSC 7501 UTF-8 title
test("util.slugify preserves Chinese work names, truncates on UTF-8 boundary, and passes git check-ref-format", function()
  assert_eq(util.slugify("日报优化"), "日报优化", "pure Chinese preserved")
  assert_eq(util.slugify("日报优化 v2：接口 & 导出！"), "日报优化-v2-接口-导出", "mixed Chinese + fullwidth/ASCII punctuation")
  assert_eq(util.slugify("  Add/Export_v1  "), "add-export_v1", "ASCII normalized")
  assert_eq(util.slugify("???"), "", "punctuation-only returns empty instead of literal 'work'")

  -- Long Chinese string (>64 bytes) truncates cleanly on 3-byte codepoint boundary
  local long_cn = string.rep("测试名", 10) -- 90 bytes
  local slug_cn = util.slugify(long_cn)
  assert_true(#slug_cn <= 64 and (#slug_cn % 3 == 0), "UTF-8 3-byte boundary preserved: len=" .. tostring(#slug_cn))
  assert_true(rex.json.encode({ slug = slug_cn }) ~= nil, "truncated UTF-8 encodes cleanly as JSON")

  local ref_chk = rex.exec({ "git", "check-ref-format", "--branch", "aiw/" .. util.slugify("日报优化 v2") })
  assert_true(ref_chk and ref_chk.ok, "Chinese branch passes git check-ref-format")

  local wrap = util.join_path(REPO_ROOT, "bin", "wf-wrap")
  local meta_cn = util.join_path(tmp_root, "meta-cn.json")
  local rw = rex.exec({ wrap, "--role", "discuss", "--title", "日报优化 : Discuss", "--meta", meta_cn, "--", "true" })
  assert_true(rw and rw.ok, "wf-wrap handles Chinese title")
end)

-- 13. Concurrent state.json control-plane updates preserved across in-flight daemon saves
test("state.save preserves concurrent user overrides, CR freeze, and discuss_block_id across daemon saves", function()
  local rdir = util.join_path(tmp_root, "race-run")
  util.mkdir_p(rdir)
  local initial = state.new_state{ project = "p", work = "w", origin_repo = "/r", clone_dir = "/c" }
  initial.stage = "working"
  initial.task_order = { "T1", "T2" }
  initial.tasks = {
    T1 = { id = "T1", status = "verifying", round = 1 },
    T2 = { id = "T2", status = "waiting", round = 2, waiting_human = true, waiting_kind = "quota" },
  }
  assert_true(state.save(rdir, initial))

  -- Daemon loads snapshot before running a long 30s test on T1
  local daemon_st = assert(state.load(rdir))

  -- Meanwhile user performs control-plane overrides + CR + resolves T2 fallback!
  local ctrl_st = assert(state.load(rdir))
  ctrl_st.overrides.discuss = "agy_carbon"
  ctrl_st.overrides.triage = "codex_astra"
  ctrl_st.discuss_block_id = "block:new-discuss"
  ctrl_st.freeze_dispatch = true
  ctrl_st.freeze_reason = "CR-001: tweak spec"
  ctrl_st.spec_version = 2
  ctrl_st.tasks.T2.override = "agy_carbon"
  ctrl_st.tasks.T2.status = "pending"
  state.clear_waiting(ctrl_st, "T2")
  assert_true(state.save(rdir, ctrl_st, { is_control = true }))

  -- Now daemon finishes T1 verification and saves its older snapshot
  daemon_st.tasks.T1.status = "done"
  assert_true(state.save(rdir, daemon_st))

  -- Reload and assert BOTH T1 completion AND all user control updates survived!
  local merged = assert(state.load(rdir))
  assert_eq(merged.tasks.T1.status, "done", "daemon T1 progress saved")
  assert_eq(merged.overrides.discuss, "agy_carbon", "discuss override preserved")
  assert_eq(merged.overrides.triage, "codex_astra", "triage override preserved")
  assert_eq(merged.discuss_block_id, "block:new-discuss", "new discuss_block_id preserved")
  assert_eq(merged.freeze_dispatch, true, "CR freeze preserved")
  assert_eq(merged.spec_version, 2, "spec_version preserved")
  assert_eq(merged.tasks.T2.override, "agy_carbon", "T2 fallback override preserved")
  assert_eq(merged.tasks.T2.status, "pending", "T2 user retry status preserved")
  assert_eq(merged.tasks.T2.waiting_human, false, "T2 waiting flag cleared")
end)

-- 14. Live ANSI box-drawing progress board ("进度框框") alignment & height clipping
test("board.render_run_box aligns mixed CJK/ASCII/box borders to exact column width and respects row budget", function()
  assert_eq(board.display_width("日报优化"), 8, "CJK 2-col width")
  assert_eq(board.display_width("┌─█░●✓┐"), 7, "box/block symbols 1-col width")

  local st = state.new_state{ project = "Project_My_Daily_News", work = "日报优化", origin_repo = "/r", clone_dir = "/c", branch = "aiw/日报优化" }
  st.stage = "working"
  st.overrides.discuss = "agy_carbon"
  st.task_order = { "T1", "T2", "T3", "T4" }
  st.tasks = {
    T1 = { id = "T1", title = "扩展午报 8 栏口播布局与双热榜栏目名次校验", complexity = "complex", status = "done", round = 1, last_profile = "agy_neon" },
    T2 = { id = "T2", title = "迁移午报与晚报频道配置、更新生产 Prompt", complexity = "complex", status = "working", round = 1 },
    T3 = { id = "T3", title = "同步更新项目 README 与流水线架构文档", complexity = "simple", status = "pending", round = 0, depends_on = { "T1", "T2" } },
    T4 = { id = "T4", title = "额外回归检查任务用于测试矮分屏裁剪", complexity = "simple", status = "pending", round = 0 },
  }
  st.active_runs = {
    ["T2:code_complex:1:100"] = { task_id = "T2", phase = "code", role = "code_complex", profile_name = "agy_neon", round = 1, started_epoch = 950 },
  }
  state.record_event(st, "dispatch", "dispatched T2")

  local cols = 104
  local lines = board.render_run_box(cfg, tmp_root, st, {
    columns = cols,
    rows = 20,
    now_epoch = 1000,
    clock = "00:50:00",
    inspect_worktrees = false,
  })
  assert_true(#lines >= 9, "box has header, tasks, event, and bottom border")
  for idx, line in ipairs(lines) do
    assert_eq(board.display_width(line), cols, "row " .. idx .. " exact width=" .. cols)
  end

  -- Short split pane (9 rows) clips tasks cleanly without overflowing rows
  local clipped = board.render_run_box(cfg, tmp_root, st, {
    columns = cols,
    rows = 9,
    now_epoch = 1000,
    inspect_worktrees = false,
    inspect_artifacts = false,
  })
  assert_true(#clipped <= 9, "clipped box fits 9 rows")
  for idx, line in ipairs(clipped) do
    assert_eq(board.display_width(line), cols, "clipped row " .. idx .. " exact width=" .. cols)
  end

  -- Narrow 41-col mobile (iPhone Rex client!) layout never exceeds 41 cols or wraps
  local narrow = board.render_run_box(cfg, tmp_root, st, {
    columns = 41,
    rows = 24,
    now_epoch = 1000,
    inspect_worktrees = false,
    inspect_artifacts = false,
  })
  for idx, line in ipairs(narrow) do
    assert_eq(board.display_width(line), 41, "narrow mobile row " .. idx .. " exact width=41")
  end

  -- Dynamic pane sizing: empty `discuss` stage takes compact ~8 rows (ratio ~0.83 on 52-row screen),
  -- expanding smoothly when multi-task DAG + active agents appear while capping board share <= 42%!
  local st_discuss = state.new_state{
    project = "oh-my-aiworkflow",
    work = "检查工作流",
    origin_repo = "/repo",
    is_git = true,
    branch = "aiw/检查工作流",
  }
  st_discuss.stage = "discuss"
  state.record_event(st_discuss, "created", "initialized discuss")
  local r_disc = board.desired_board_rows(cfg, tmp_root, st_discuss, { columns = 185, inspect_artifacts = false })
  assert_true(r_disc >= 7 and r_disc <= 9, "discuss board needs only ~8 rows, got " .. tostring(r_disc))
  local ratio_disc = board.compute_board_split_ratio(r_disc, 52)
  assert_true(ratio_disc >= 0.80 and ratio_disc <= 0.88, "discuss split gives >80% to Discuss on 52-row display, got " .. tostring(ratio_disc))

  local r_work = board.desired_board_rows(cfg, tmp_root, st, { columns = 185, inspect_artifacts = false })
  assert_true(r_work > r_disc, "3-task working board requests more rows than 0-task discuss board")
  local ratio_work = board.compute_board_split_ratio(r_work, 52)
  assert_true(ratio_work < ratio_disc and ratio_work >= 0.55, "working split allocates more room to board while keeping >=55% for Discuss")

  local ratio_huge = board.compute_board_split_ratio(40, 52)
  assert_true(ratio_huge >= 0.55, "huge task list never starves Discuss pane below 55%")

  -- Pre-dispatch `plan_review` (`PR` row) renders on the Progress Board just like formal tasks!
  local st_pr = state.new_state{
    project = "Project_My_Daily_News",
    work = "评审看板测试",
    origin_repo = "/repo",
    is_git = true,
    branch = "aiw/评审看板测试",
  }
  st_pr.stage = "plan_review"
  st_pr.plan_review_round = 1
  st_pr.task_order = { "T1", "T2" }
  st_pr.tasks = {
    T1 = { id = "T1", title = "核心状态机重构", complexity = "complex", status = "pending", owns = { "a.lua", "b.lua" } },
    T2 = { id = "T2", title = "更新说明文档", complexity = "simple", status = "pending", owns = { "README.md" } },
  }
  st_pr.active_runs = {
    PLAN_REVIEW = {
      run_key = "PLAN_REVIEW",
      role = "plan_review",
      phase = "plan_review",
      round = 1,
      profile_name = "claude_fable",
      tool = "claude",
      model = "claude-fable-5-2",
      started_epoch = 955,
    },
  }
  local pr_box = board.render_run_box(cfg, tmp_root, st_pr, {
    columns = 120,
    rows = 24,
    now_epoch = 1000,
    inspect_worktrees = false,
    inspect_artifacts = false,
  })
  local pr_joined = table.concat(pr_box, "\n")
  assert_true(pr_joined:find("▶ PR %[方案评审中 · 45s%]", 1) ~= nil, "live spotlight shows ▶ PR [方案评审中 · 45s]")
  assert_true(pr_joined:find("● 方案评审中", 1, true) ~= nil, "table row shows ● 方案评审中")
  assert_true(pr_joined:find("○ 等 PR 评审", 1, true) ~= nil, "subtask rows show ○ 等 PR 评审 with difficulty routing")
  for idx, line in ipairs(pr_box) do
    assert_eq(board.display_width(line), 120, "PR wide board row " .. idx .. " exact width=120")
  end
  local pr_narrow = board.render_run_box(cfg, tmp_root, st_pr, {
    columns = 41,
    rows = 24,
    now_epoch = 1000,
    inspect_worktrees = false,
    inspect_artifacts = false,
  })
  for idx, line in ipairs(pr_narrow) do
    assert_eq(board.display_width(line), 41, "PR narrow mobile row " .. idx .. " exact width=41")
  end
end)

-- 15. Stream-JSON NDJSON parsing & live human-readable worker pane formatter (agy, claude, codex)
test("stream_view formats live actions and agent.parse_output decodes stream-json NDJSON for all 3 CLIs", function()
  local agy_ndjson = table.concat({
    '{"event":"init","conversation_id":"conv-stream-1","init":{"model":"gemini-4-neon-high","cwd":"/repo"}}',
    '{"event":"step_update","step_update":{"step_index":1,"state":"ACTIVE","step_type":"tool","tool_name":"edit_file","tool_info":{"name":"edit_file","parameters":{"Path":"/repo/src/app.py"}}}}',
    '{"event":"step_update","step_update":{"step_index":2,"state":"ACTIVE","step_type":"tool","tool_name":"run_command","tool_info":{"name":"run_command","parameters":{"CommandLine":"pytest -q"}}}}',
    '{"event":"result","result":{"conversation_id":"conv-stream-1","status":"SUCCESS","response":"All green"}}',
  }, "\n")
  local pa = agent.parse_output("agy", agy_ndjson)
  assert_eq(pa.session_id, "conv-stream-1", "agy stream-json conversation_id")
  assert_eq(pa.text, "All green", "agy stream-json response")

  local claude_ndjson = table.concat({
    '{"type":"system","subtype":"init","session_id":"cl-stream-2","cwd":"/repo"}',
    '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"StructuredOutput","input":{"verdict":"pass","summary":"ok","test_coverage_ok":true,"findings":[]}}]}}',
    '{"type":"result","subtype":"success","is_error":false,"duration_api_ms":1200,"session_id":"cl-stream-2","result":""}',
  }, "\n")
  local pc = agent.parse_output("claude", claude_ndjson)
  assert_eq(pc.ok, true, "claude stream-json ok")
  assert_eq(pc.session_id, "cl-stream-2", "claude stream-json session_id")
  assert_true(type(pc.structured) == "table" and pc.structured.verdict == "pass", "claude StructuredOutput extracted")

  local f1 = stream_view.format_line('{"event":"step_update","step_update":{"state":"ACTIVE","step_type":"tool","tool_name":"edit_file","tool_info":{"parameters":{"Path":"/repo/src/app.py"}}}}', "/repo")
  assert_true(f1 and f1.display:find("src/app.py", 1, true) ~= nil, "agy edit_file formatted cleanly")
  assert_eq(f1.summary, "修改 src/app.py", "agy summary relative path")

  local f2 = stream_view.format_line('{"type":"item.started","item":{"type":"command_execution","command":"/bin/zsh -lc \'uv run pytest -q\'"}}', "/repo")
  assert_true(f2 and f2.summary == "执行: uv run pytest -q", "codex shell wrapper stripped")

  local log_f = util.join_path(tmp_root, "live-worker.log")
  util.atomic_write(log_f, table.concat({
    '{"event":"init","conversation_id":"c1","init":{"model":"gemini-4-neon-high","cwd":"/repo"}}',
    '{"event":"step_update","step_update":{"state":"ACTIVE","step_type":"tool","tool_name":"run_command","tool_info":{"parameters":{"CommandLine":"pytest tests/test_cli.py"}}}}',
  }, "\n") .. "\n")
  assert_eq(stream_view.latest_action_from_log(log_f, "/repo"), "执行: pytest tests/test_cli.py", "board reads latest live action from stream-json log")
end)

-- 16. Syntax check across all Lua files in lua/, rex/, and tests/
test("syntax: all lua/ rex/ tests/ files pass loadfile", function()
  local ok_syn, count, fails = H.check_syntax()
  assert_true(count >= 10, "expected >= 10 .lua files checked, got " .. tostring(count))
  assert_true(ok_syn, "Lua syntax errors:\n- " .. table.concat(fails, "\n- "))
end)

-- 17. Role prompt contracts enforce Deslop iron rules, Red-Then-Green bug reproduction, Prove It Works evidence & Review-to-Lint ratchet
test("role prompt contracts enforce Deslop rules, red-then-green reproduction, behavioral evidence, and review-to-lint ratchet", function()
  local p_plan = agent.compose_prompt(cfg, "plan", "decompose spec")
  local p_pr = agent.compose_prompt(cfg, "plan_review", "audit plan")
  local p_code_s = agent.compose_prompt(cfg, "code_simple", "implement T1")
  local p_code_c = agent.compose_prompt(cfg, "code_complex", "implement T2")
  local p_rev = agent.compose_prompt(cfg, "review", "review T1")
  local p_sum = agent.compose_prompt(cfg, "summary", "write summary")

  -- 1. Deslop 3 iron rules in both code roles and independent review role
  for _, kp in ipairs({ { "code_simple", p_code_s }, { "code_complex", p_code_c }, { "review", p_rev } }) do
    local rname, txt = kp[1], kp[2]
    assert_true(txt:find("Deslop Iron Rules", 1, true) ~= nil, rname .. " includes Deslop Iron Rules")
    assert_true(txt:find("禁假测试", 1, true) ~= nil, rname .. " forbids mocked-out self-tests")
    assert_true(txt:find("禁吞异常与创可贴特判", 1, true) ~= nil, rname .. " forbids swallowed exceptions & hardcoded test hacks")
    assert_true(txt:find("禁叙事废话注释与僵尸代码", 1, true) ~= nil, rname .. " forbids narrative changelog comments & dead code")
  end

  -- 2. Red-Then-Green defect reproduction gate across plan, plan_review, and code
  assert_true(p_plan:find("先红后绿", 1, true) ~= nil, "plan requires red-then-green test_points for bug fixes")
  assert_true(p_pr:find("先红后绿", 1, true) ~= nil and p_pr:find("accept_cmd_ok", 1, true) ~= nil, "plan_review enforces red-then-green test_points gate")
  assert_true(p_code_s:find("Red-Then-Green", 1, true) ~= nil, "code enforces Red-Then-Green reproduction assertion")

  -- 3. Physical behavioral evidence (Prove It Works) in code and summary
  assert_true(p_code_s:find("Prove It Works", 1, true) ~= nil, "code requires Prove It Works behavioral output in result-N.md")
  assert_true(p_sum:find("Prove It Works", 1, true) ~= nil, "summary aggregates Prove It Works behavioral evidence")

  -- 4. Review-to-Lint regression ratchet suggestions in summary
  assert_true(p_sum:find("Review-to-Lint Ratchet", 1, true) ~= nil, "summary includes Review-to-Lint regression ratchet suggestions")
end)

-- Auto-discover and run all unit test modules in tests/unit/*.lua
H.load_unit_dir(util.join_path(REPO_ROOT, "tests", "unit"))

-- Guard against ANY offline unit test leaking live Rex workspaces onto the connected Rex server
local live_sessions_after = capture_live_session_set()
if live_sessions_before and live_sessions_after then
  local leaked = {}
  for sid, lbl in pairs(live_sessions_after) do
    if live_sessions_before[sid] == nil then
      leaked[#leaked + 1] = lbl .. " (" .. sid .. ")"
    end
  end
  if #leaked > 0 then
    table.sort(leaked)
    H.record_failure("isolation: zero live Rex sessions leaked", "offline test suite leaked live Rex session(s): " .. table.concat(leaked, ", "))
  end
end

-- Clean up harness-owned temporary directories; cleanup failures fail the suite
local clean_ok, clean_errs = H.cleanup_all()
if not clean_ok then
  H.record_failure("cleanup: tmpdirs", table.concat(clean_errs or {}, "; "))
end

local summary = H.summary()
if summary.skipped > 0 then
  print(string.format("\nSUMMARY: %d passed, %d failed (%d skipped, only=%s)", summary.passed, summary.failed, summary.skipped, tostring(H.get_filter())))
else
  print(string.format("\nSUMMARY: %d passed, %d failed", summary.passed, summary.failed))
end
if summary.failed > 0 then
  error("Test failures:\n- " .. table.concat(summary.errors, "\n- "), 0)
end
return { passed = summary.passed, failed = summary.failed, skipped = summary.skipped }
