-- Unit tests for T4: failure signature normalization, NEEDS_SPEC_CHANGE reporting,
-- active runtime budget & extend_budget, and CR/summary trailing whitespace cleanup.
-- Covers F053, F066, F067, F076 completely offline (no live Rex sessions or real CLIs).

return function(H)
  local util = require("util")
  local config = require("config")
  local verify = require("verify")
  local state = require("state")
  local daemon = require("daemon")
  local git = require("git")
  local agent = require("agent")
  local rexc = require("rex_compat")
  local handoff = require("handoff")

  local test = H.test
  local assert_eq = H.assert_eq
  local assert_true = H.assert_true

  local function run_main_cmd(repo_root, args_tbl)
    local a = util.deepcopy(args_tbl)
    a.repo_root = repo_root
    local restore = H.stub(rex, "args", a)
    local fn, lerr = loadfile(util.join_path(H.REPO_ROOT, "lua", "main.lua"))
    assert_true(fn ~= nil, "loadfile lua/main.lua failed: " .. tostring(lerr))
    local ok, res = pcall(fn)
    restore()
    assert_true(ok, "main.lua cmd=" .. tostring(a.cmd) .. " failed: " .. tostring(res))
    return res
  end

  local function stub_daemon_io()
    local spawned = {}
    H.stub(rexc, "spawn_pane", function(opts)
      local id = #spawned + 1
      spawned[id] = opts
      return {
        block_id = "blk-" .. tostring(id),
        window_id = "win-" .. tostring(id),
        detached = true,
      }
    end)
    H.stub(rexc, "close_block", function() return true end)
    H.stub(rexc, "reveal_block", function() return true end)
    H.stub(rexc, "list_blocks", function() return {} end)
    H.stub(rexc, "block_exists", function() return false end)
    H.stub(handoff, "notify_conductor_if_needed", function() return true end)
    H.stub(handoff, "notify_conductor_completion", function() return true end)
    return spawned
  end

  local function make_worktree_fixture(tmp, label, cfg_opts)
    local cfg, info = H.make_cfg(tmp, { tag = label, overrides = cfg_opts })
    local iso_repo = H.make_repo_cfg(util.join_path(tmp, "iso-repo-" .. label), cfg)
    local origin = H.git_repo(util.join_path(tmp, "origin-" .. label), {
      files = {
        ["src/app.lua"] = "return 1\n",
        ["tests/test_app.lua"] = "return true\n",
      },
    })
    local clone_dir = util.join_path(info.work_root, "proj-" .. label, "work-" .. label)
    local cloned, cerr = git.clone_local(origin, clone_dir, "main", "aiw/work-" .. label)
    assert_true(cloned ~= nil, "clone_local failed: " .. tostring(cerr))
    local wt_dir = util.normalize_path(clone_dir) .. ".worktrees/1"
    local wt, werr = git.ensure_worktree(clone_dir, wt_dir, "aiw/work-" .. label .. "-T1", "aiw/work-" .. label)
    assert_true(wt ~= nil, "ensure_worktree failed: " .. tostring(werr))

    local rdir = state.run_dir(cfg, "proj-" .. label, "work-" .. label)
    util.mkdir_p(rdir)
    local spec_path = util.join_path(rdir, "01-spec.md")
    assert_true(util.atomic_write(spec_path, "# Spec v1\n"))

    local st = state.new_state{
      project = "proj-" .. label,
      work = "work-" .. label,
      origin_repo = origin,
      clone_dir = clone_dir,
      cloned = true,
      base_branch = "main",
      branch = "aiw/work-" .. label,
      docs_dir = "docs/work-" .. label,
      spec_path = spec_path,
      session_id = "stub-session-" .. label,
    }
    st.stage = "working"
    st.task_order = { "T1" }
    st.tasks = {
      T1 = {
        id = "T1",
        title = "Implement feature",
        description = "Demo task description",
        complexity = "simple",
        depends_on = {},
        owns = { "src/app.lua" },
        test_points = { "handles bounds" },
        accept_cmd = "true",
        status = "working",
        round = 1,
        worktree_slot = 1,
        worktree_dir = wt.worktree_dir,
        task_branch = wt.branch,
        base_sha = wt.base_sha,
      },
    }
    assert_true(state.save(rdir, st))
    return {
      cfg = cfg,
      iso_repo = iso_repo,
      st = st,
      rdir = rdir,
      info = info,
      origin = origin,
      clone_dir = clone_dir,
      wt_dir = wt.worktree_dir,
      tdir = state.task_dir(rdir, "T1"),
    }
  end

  local function find_active_by_phase(st, phase)
    for _, rec in pairs(st.active_runs or {}) do
      if rec and rec.phase == phase then return rec end
    end
    return nil
  end

  -- 1. F076: Identical pytest failure with different pass counts, durations, and progress %
  --    produces identical signature and trips thrashing on the 2nd failure.
  test("failure_budget: identical pytest failures with differing pass/duration/progress match and trip thrash on 2nd hit", function()
    -- Direct spec example (including >60s parenthesized hh:mm:ss duration)
    local direct_1 = util.error_signature("1 failed, 1571 passed in 29.08s")
    local direct_2 = util.error_signature("1 failed, 1572 passed in 30.65s")
    local direct_3 = util.error_signature("1 failed, 1573 passed in 61.20s (0:01:01)")
    assert_eq(direct_1, direct_2, "direct pytest summary lines with different pass/duration must match")
    assert_eq(direct_1, direct_3, "pytest summary crossing 60s with (h:mm:ss) must still match")

    local eq_bar = string.rep("=", 20)
    local pytest_out_1 = table.concat({
      "tests/test_limits.py::test_upper_bound FAILED [ 42%]",
      eq_bar .. " FAILURES " .. eq_bar,
      "___ test_upper_bound ___",
      "tests/test_limits.py:120: in test_upper_bound",
      "    with pytest.raises(ValueError):",
      "E   Failed: DID NOT RAISE <class 'ValueError'>",
      eq_bar .. " short test summary info " .. eq_bar,
      "FAILED tests/test_limits.py::test_upper_bound - Failed: DID NOT RAISE <class 'ValueError'>",
      eq_bar .. " 1 failed, 1571 passed in 29.08s " .. eq_bar,
    }, "\n")
    local pytest_out_2 = table.concat({
      "tests/test_limits.py::test_upper_bound FAILED [ 41%]",
      eq_bar .. " FAILURES " .. eq_bar,
      "___ test_upper_bound ___",
      "tests/test_limits.py:120: in test_upper_bound",
      "    with pytest.raises(ValueError):",
      "E   Failed: DID NOT RAISE <class 'ValueError'>",
      eq_bar .. " short test summary info " .. eq_bar,
      "FAILED tests/test_limits.py::test_upper_bound - Failed: DID NOT RAISE <class 'ValueError'>",
      string.rep("=", 18) .. " 1 failed, 1572 passed, 2 warnings in 30.65s " .. string.rep("=", 18),
    }, "\n")

    local sig1 = util.error_signature(pytest_out_1)
    local sig2 = util.error_signature(pytest_out_2)
    assert_eq(sig1, sig2, "full pytest outputs with same failing test must have identical signature")

    -- End-to-end thrashing breaker via daemon.handle_code_done across 2 rounds
    local tmp = H.tmpdir("wf-t4-thrash")
    local ctx = make_worktree_fixture(tmp, "thrash")
    local spawned = stub_daemon_io()

    local call_n = 0
    H.stub(verify, "run_shell_check", function(_cwd, _cmd, log_path)
      call_n = call_n + 1
      local out = (call_n == 1) and pytest_out_1 or pytest_out_2
      util.mkdir_p(util.dirname(log_path))
      util.atomic_write(log_path, out)
      return {
        ok = false,
        exit_code = 1,
        timed_out = false,
        output = out,
        signature = util.error_signature(out),
        log_path = log_path,
      }
    end)

    -- Round 1 fails -> dispatches rework round 2
    daemon.handle_code_done(ctx, { task_id = "T1", round = 1, role = "code_simple" })
    assert_eq(ctx.st.waiting_human, false, "1st failure should rework instead of stopping")
    assert_eq(ctx.st.tasks.T1.round, 2, "round incremented to 2")
    assert_eq(#spawned, 1, "rework round 2 spawned")
    assert_eq(#ctx.st.tasks.T1.error_signatures, 1, "1st signature recorded")

    -- Round 2 fails with same failing test but 1572 passed / 30.65s -> trips thrashing immediately!
    daemon.handle_code_done(ctx, { task_id = "T1", round = 2, role = "code_simple" })
    assert_eq(ctx.st.waiting_human, true, "2nd matching failure must trip thrashing gate")
    assert_eq(ctx.st.waiting_kind, "thrashing", "waiting_kind must be thrashing")
    assert_eq(ctx.st.tasks.T1.status, "waiting", "task stops in waiting")
    assert_eq(ctx.st.tasks.T1.round, 2, "must NOT dispatch round 3")
    assert_eq(#spawned, 1, "no round 3 spawned after thrash")
  end)

  -- 2. F076: Different failing test cases yield different signatures across pytest, repo FAIL format, and plain errors
  test("failure_budget: different failing tests produce different signatures for pytest, repo FAIL format, and plain errors", function()
    local eq_bar = string.rep("=", 16)
    local py_a = table.concat({
      eq_bar .. " FAILURES " .. eq_bar,
      "FAILED tests/test_math.py::test_add_overflow - AssertionError: expected 10",
      eq_bar .. " 1 failed, 50 passed in 1.20s " .. eq_bar,
    }, "\n")
    local py_b = table.concat({
      eq_bar .. " FAILURES " .. eq_bar,
      "FAILED tests/test_math.py::test_div_zero - AssertionError: expected 10",
      eq_bar .. " 1 failed, 50 passed in 1.20s " .. eq_bar,
    }, "\n")
    assert_true(util.error_signature(py_a) ~= util.error_signature(py_b), "different pytest test names must differ")

    -- Repo FAIL format: same FAIL line with different SUMMARY pass count matches; different FAIL line differs
    local repo_1 = table.concat({
      "PASS  suite alpha",
      "PASS  failure_budget: error signature check",
      "FAIL  budget gate check -> expected waiting, got working",
      "SUMMARY: 15 passed, 1 failed",
    }, "\n")
    local repo_2 = table.concat({
      "PASS  suite alpha",
      "PASS  failure_budget: error signature check",
      "PASS  failure_budget: newly added error handling test",
      "FAIL  budget gate check -> expected waiting, got working",
      "SUMMARY: 16 passed, 1 failed",
    }, "\n")
    local repo_other = table.concat({
      "PASS  suite alpha",
      "FAIL  scope drift check -> expected waiting, got working",
      "SUMMARY: 15 passed, 1 failed",
    }, "\n")
    assert_eq(util.error_signature(repo_1), util.error_signature(repo_2), "same repo FAIL with different pass total (including PASS lines naming error/fail) must match")
    assert_true(util.error_signature(repo_1) ~= util.error_signature(repo_other), "different repo FAIL cases must differ")

    -- Pytest verbose PASSED lines naming error/fail + compact dot-progress lines must not pollute signature
    local py_v1 = table.concat({
      "tests/test_error_cases.py::test_fail_fast PASSED [ 10%]",
      "tests/test_error_cases.py ..F. [ 40%]",
      "tests/test_limits.py::test_cap FAILED [ 80%]",
      "FAILED tests/test_limits.py::test_cap - AssertionError: cap exceeded",
      "1 failed, 10 passed in 2.10s",
    }, "\n")
    local py_v2 = table.concat({
      "tests/test_error_cases.py::test_fail_fast PASSED [  8%]",
      "tests/test_error_cases.py::test_error_retry PASSED [ 16%]",
      "tests/test_error_cases.py ..F.. [ 45%]",
      "tests/test_limits.py::test_cap FAILED [ 82%]",
      "FAILED tests/test_limits.py::test_cap - AssertionError: cap exceeded",
      "1 failed, 11 passed in 1m 03s",
    }, "\n")
    assert_eq(util.error_signature(py_v1), util.error_signature(py_v2), "extra PASSED lines naming error/fail, dot progress with F, and different duration format must match")

    -- Plain errors
    local err_1 = "2026-12-31T01:00:00Z RuntimeError: connection refused at 0xabcd1234 (42.5ms)"
    local err_2 = "2026-12-31T02:30:11Z RuntimeError: connection refused at 0x99998888 (91.0ms)"
    local err_3 = "2026-12-31T02:30:11Z KeyError: missing field 'token' at 0x99998888 (91.0ms)"
    assert_eq(util.error_signature(err_1), util.error_signature(err_2), "same plain error with volatile fields matches")
    assert_true(util.error_signature(err_1) ~= util.error_signature(err_3), "different plain errors differ")
  end)

  -- 3. F066: Accept failure + NEEDS_SPEC_CHANGE stops at spec_change gate (no rework, no failure sig, keeps worker words)
  --    AND unfreeze resumes task with round 1 result & test log paths in task.md
  test("failure_budget: accept failure with NEEDS_SPEC_CHANGE halts at spec_change gate and unfreeze carries result+log paths", function()
    local tmp = H.tmpdir("wf-t4-spec-fail")
    local ctx = make_worktree_fixture(tmp, "specfail")
    local spawned = stub_daemon_io()

    local worker_words = "owns 清单漏掉了 tests/test_legacy.py，必须修改旧断言或调整规格上限"
    util.mkdir_p(ctx.tdir)
    local res1_path = util.join_path(ctx.tdir, "result-1.md")
    assert_true(util.atomic_write(res1_path, table.concat({
      "# Result Round 1",
      "",
      "- Changed: src/app.lua",
      "NEEDS_SPEC_CHANGE: " .. worker_words,
    }, "\n") .. "\n"))

    ctx.st.tasks.T1.accept_cmd = "echo 'AssertionError: legacy expectation failed' >&2; exit 1"
    assert_true(state.save(ctx.rdir, ctx.st))

    daemon.handle_code_done(ctx, { task_id = "T1", round = 1, role = "code_simple" })

    assert_eq(ctx.st.waiting_human, true, "must stop at waiting gate")
    assert_eq(ctx.st.waiting_kind, "spec_change", "waiting_kind must be spec_change")
    assert_eq(ctx.st.freeze_dispatch, true, "freeze_dispatch must be true")
    assert_eq(ctx.st.tasks.T1.status, "waiting", "task status waiting")
    assert_eq(ctx.st.tasks.T1.waiting_kind, "spec_change", "task waiting_kind spec_change")
    assert_true(tostring(ctx.st.waiting_reason):find(worker_words, 1, true) ~= nil, "run waiting_reason includes worker original wording")
    assert_true(tostring(ctx.st.tasks.T1.waiting_reason):find(worker_words, 1, true) ~= nil, "task waiting_reason includes worker original wording")
    assert_eq(#spawned, 0, "must NOT dispatch next round")
    assert_eq(ctx.st.tasks.T1.round, 1, "round must stay at 1")
    assert_eq(#(ctx.st.tasks.T1.error_signatures or {}), 0, "must NOT record error signature")

    -- Conductor updates 02-plan.json (adding tests/test_legacy.py to owns) and calls resolve action=unfreeze
    local updated_plan = H.sample_plan({
      tasks = {
        {
          id = "T1",
          title = "Implement feature",
          description = "Updated task description with expanded owns",
          complexity = "simple",
          depends_on = {},
          owns = { "src/app.lua", "tests/test_legacy.py" },
          test_points = { "handles bounds", "legacy test updated" },
          accept_cmd = "true",
        },
      },
    })
    assert_true(util.write_json(util.join_path(ctx.rdir, "02-plan.json"), updated_plan, true))

    local unf = run_main_cmd(ctx.iso_repo, {
      cmd = "resolve",
      run_dir = ctx.rdir,
      action = "unfreeze",
    })
    assert_eq(unf.ok, true, "unfreeze succeeded")
    assert_eq(unf.freeze_dispatch, false, "unfreeze cleared freeze_dispatch")
    assert_eq(unf.requeued[1], "T1", "T1 requeued by unfreeze")

    -- Daemon reconciles -> dispatches T1 round 2 with updated owns and previous result + test log paths in task.md
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.freeze_dispatch, false, "daemon synced unfreeze")
    assert_eq(ctx.st.waiting_human, false, "waiting cleared")
    assert_eq(ctx.st.tasks.T1.status, "working", "T1 resumed to working")
    assert_eq(ctx.st.tasks.T1.round, 2, "T1 entered round 2")
    assert_eq(#spawned, 1, "round 2 code pane spawned")
    assert_true(util.contains(ctx.st.tasks.T1.owns, "tests/test_legacy.py"), "updated owns applied after unfreeze")

    local brief = util.read_file(util.join_path(ctx.tdir, "task.md")) or ""
    local expected_test_log = util.join_path(ctx.tdir, "test-1.log")
    assert_true(brief:find(res1_path, 1, true) ~= nil, "round 2 task.md must include round 1 result path: " .. brief)
    assert_true(brief:find(expected_test_log, 1, true) ~= nil, "round 2 task.md must include round 1 test log path: " .. brief)
  end)

  -- 4. F066: Empty, "无", "none", or mid-line mentions of NEEDS_SPEC_CHANGE do NOT trigger gate
  test("failure_budget: blank/wu/none or mid-line NEEDS_SPEC_CHANGE does not trigger spec_change gate", function()
    assert_eq(verify.extract_spec_change_notice("NEEDS_SPEC_CHANGE:"), nil, "empty value ignored")
    assert_eq(verify.extract_spec_change_notice("NEEDS_SPEC_CHANGE:    "), nil, "whitespace-only ignored")
    assert_eq(verify.extract_spec_change_notice("NEEDS_SPEC_CHANGE: 无"), nil, "Chinese '无' ignored")
    assert_eq(verify.extract_spec_change_notice("NEEDS_SPEC_CHANGE: 无。"), nil, "Chinese '无。' ignored")
    assert_eq(verify.extract_spec_change_notice("NEEDS_SPEC_CHANGE: none"), nil, "lowercase none ignored")
    assert_eq(verify.extract_spec_change_notice("NEEDS_SPEC_CHANGE: None."), nil, "capitalized None. ignored")
    assert_eq(verify.extract_spec_change_notice("NEEDS_SPEC_CHANGE: NONE"), nil, "uppercase NONE ignored")
    assert_eq(
      verify.extract_spec_change_notice("本次实现顺利，未遇到需要上报 NEEDS_SPEC_CHANGE: 改规格 的情况。"),
      nil,
      "mid-line mention must NOT trigger"
    )
    assert_eq(
      verify.extract_spec_change_notice("  NEEDS_SPEC_CHANGE: 无法在不改规格的情况下通过旧测试  "),
      "无法在不改规格的情况下通过旧测试",
      "real sentence starting with '无' is NOT filtered as literal '无'"
    )

    -- Confirm in handle_code_done that non-triggering text falls through to normal failure rework
    local tmp = H.tmpdir("wf-t4-spec-noop")
    local ctx = make_worktree_fixture(tmp, "specnoop")
    local spawned = stub_daemon_io()

    util.mkdir_p(ctx.tdir)
    assert_true(util.atomic_write(util.join_path(ctx.tdir, "result-1.md"), table.concat({
      "# Result Round 1",
      "说明：本文中提到 NEEDS_SPEC_CHANGE: 不是行首标记",
      "NEEDS_SPEC_CHANGE: 无",
      "NEEDS_SPEC_CHANGE: none",
      "NEEDS_SPEC_CHANGE:   ",
    }, "\n") .. "\n"))

    ctx.st.tasks.T1.accept_cmd = "echo 'AssertionError: unit failure' >&2; exit 1"
    assert_true(state.save(ctx.rdir, ctx.st))

    daemon.handle_code_done(ctx, { task_id = "T1", round = 1, role = "code_simple" })
    assert_eq(ctx.st.waiting_human, false, "non-triggering markers must not stop at spec_change gate")
    assert_eq(ctx.st.freeze_dispatch, false, "must not freeze dispatch")
    assert_eq(ctx.st.tasks.T1.round, 2, "must rework normally into round 2")
    assert_eq(#spawned, 1, "rework spawned normally")
    assert_eq(#ctx.st.tasks.T1.error_signatures, 1, "failure signature recorded normally")
  end)

  -- 5. F066: Accept passes + NEEDS_SPEC_CHANGE proceeds to review, attaches note to review & triage prompts, records warning
  test("failure_budget: accept pass with NEEDS_SPEC_CHANGE enters review, attaches note to review & triage prompts, logs warning", function()
    local tmp = H.tmpdir("wf-t4-spec-pass")
    local ctx = make_worktree_fixture(tmp, "specpass")
    local spawned = stub_daemon_io()

    local note = "边界条件在 spec 中有歧义，建议确认空列表是否返回 400"
    util.mkdir_p(ctx.tdir)
    assert_true(util.atomic_write(util.join_path(ctx.tdir, "result-1.md"), "# Result\nNEEDS_SPEC_CHANGE: " .. note .. "\n"))
    assert_true(util.write_file(util.join_path(ctx.wt_dir, "src/app.lua"), "return 2\n"))
    ctx.st.tasks.T1.accept_cmd = "echo ok && exit 0"
    assert_true(state.save(ctx.rdir, ctx.st))

    daemon.handle_code_done(ctx, { task_id = "T1", round = 1, role = "code_simple" })

    assert_eq(ctx.st.waiting_human, false, "passing accept must NOT block at spec_change gate")
    assert_eq(ctx.st.freeze_dispatch, false, "must not freeze")
    assert_eq(ctx.st.tasks.T1.status, "reviewing", "task proceeds normally to reviewing")
    assert_eq(#spawned, 1, "review spawned")

    local rev_run = find_active_by_phase(ctx.st, "review")
    assert_true(rev_run ~= nil, "active review run recorded")
    assert_true(tostring(rev_run.prompt):find(note, 1, true) ~= nil, "review prompt includes worker NEEDS_SPEC_CHANGE note")

    local warned = false
    for _, w in ipairs(ctx.st.warnings or {}) do
      if tostring(w):find(note, 1, true) ~= nil then warned = true; break end
    end
    assert_true(warned, "st.warnings must record worker NEEDS_SPEC_CHANGE note")

    -- Review returns a finding -> enters triage; triage prompt must ALSO carry the worker note
    ctx.st.active_runs = {}
    local rev_out = H.sample_review({
      findings = {
        { id = "F1", severity = "major", location = "src/app.lua:1", issue = "edge case unclear", suggestion = "clarify empty list" },
      },
    })
    daemon.handle_review_done(ctx, {
      task_id = "T1",
      role = "review",
      phase = "review",
      round = 1,
      attempt = 1,
      cwd = ctx.wt_dir,
      prompt = rev_run.prompt,
    }, { ok = true, structured = rev_out, text = rex.json.encode(rev_out) })

    assert_eq(ctx.st.tasks.T1.status, "triaging", "enters triage normally")
    local tri_run = find_active_by_phase(ctx.st, "triage")
    assert_true(tri_run ~= nil, "active triage run recorded")
    assert_true(tostring(tri_run.prompt):find(note, 1, true) ~= nil, "triage prompt must include worker NEEDS_SPEC_CHANGE note")

    -- Missing result-N.md returns explicit reason and surfaces warning + review prompt note (not treated as silent ok)
    local tmp_miss = H.tmpdir("wf-t4-res-missing")
    local ctx_miss = make_worktree_fixture(tmp_miss, "resmiss")
    local spawned_miss = stub_daemon_io()
    local miss_path = util.join_path(ctx_miss.tdir, "result-1.md")
    local m_notice, m_err = verify.read_spec_change_notice(miss_path)
    assert_eq(m_notice, nil, "missing result file yields nil notice")
    assert_true(type(m_err) == "string" and m_err:find("missing", 1, true) ~= nil, "missing result file returns explicit reason")
    assert_true(util.write_file(util.join_path(ctx_miss.wt_dir, "src/app.lua"), "return 3\n"))
    ctx_miss.st.tasks.T1.accept_cmd = "true"
    assert_true(state.save(ctx_miss.rdir, ctx_miss.st))
    daemon.handle_code_done(ctx_miss, { task_id = "T1", round = 1, role = "code_simple" })
    assert_eq(#spawned_miss, 1, "review still spawned when accept passes without result-1.md")
    local miss_warned = false
    for _, w in ipairs(ctx_miss.st.warnings or {}) do
      if tostring(w):find("result file missing", 1, true) ~= nil then miss_warned = true; break end
    end
    assert_true(miss_warned, "missing result-1.md recorded explicitly in warnings")
    local rev_miss = find_active_by_phase(ctx_miss.st, "review")
    assert_true(rev_miss ~= nil and tostring(rev_miss.prompt):find("result file missing", 1, true) ~= nil, "review prompt warns when result-1.md is missing")
  end)

  -- 6. F053: Active runtime budget (busy_seconds) ignores created_epoch age, idle/wait/stopped time,
  --    counts active model + test time, and stops at budget gate when busy_seconds exceeds max_run_seconds.
  test("failure_budget: created_epoch > 5.5h with small busy_seconds still dispatches; busy_seconds over limit hits budget gate", function()
    local tmp = H.tmpdir("wf-t4-busy-budget")
    local ctx = make_worktree_fixture(tmp, "busybudget", {
      max_run_seconds = 14400,
      max_total_invocations = 40,
    })
    local spawned = stub_daemon_io()

    -- Verify legacy state.json lacking busy_seconds / budget_bonus loads with safe defaults
    local legacy_raw = util.read_json(state.state_path(ctx.rdir))
    legacy_raw.busy_seconds = nil
    legacy_raw.budget_bonus = nil
    assert_true(util.write_json(state.state_path(ctx.rdir), legacy_raw, true))
    local loaded_legacy = assert(state.load(ctx.rdir))
    assert_eq(loaded_legacy.busy_seconds, 0, "legacy state defaults busy_seconds=0")
    assert_eq(loaded_legacy.budget_bonus.invocations, 0, "legacy state defaults budget_bonus.invocations=0")
    assert_eq(loaded_legacy.budget_bonus.seconds, 0, "legacy state defaults budget_bonus.seconds=0")

    -- Injectable clock: created_epoch is 5.5 hours (19800s) before now, but busy_seconds is tiny (12s)
    local fake_now = 200000
    ctx.now = function() return fake_now end
    ctx.st = loaded_legacy
    ctx.st.created_epoch = fake_now - 19800
    ctx.st.busy_seconds = 12
    ctx.st.tasks.T1.status = "pending"
    ctx.st.tasks.T1.round = 0
    assert_true(state.save(ctx.rdir, ctx.st))

    -- Reconcile dispatches T1 even though wall-clock age > 5.5h!
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_human, false, "must not hit budget gate when busy_seconds is small")
    assert_eq(#spawned, 1, "T1 dispatched despite created_epoch > 5.5h ago")
    assert_eq(ctx.st.tasks.T1.status, "working", "T1 working")

    -- Keep T1's active block alive in list_blocks so reconcile treats it as still running
    local active_rec = find_active_by_phase(ctx.st, "code")
    assert_true(active_rec ~= nil and active_rec.block_id ~= nil, "active code run has block_id")
    H.stub(rexc, "list_blocks", function()
      return { { block_id = active_rec.block_id } }
    end)

    -- While T1 is running in active_runs, 100s elapse -> busy_seconds increases by 100 (12 -> 112)
    fake_now = fake_now + 100
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.busy_seconds, 112, "active model run time accumulated into busy_seconds")
    assert_eq(#spawned, 1, "T1 still running, no extra spawn")

    -- Simulate daemon stopped for 10000s (fresh ctx2 without _last_busy_epoch) -> stopped time NOT counted!
    fake_now = fake_now + 10000
    local ctx2 = { cfg = ctx.cfg, st = assert(state.load(ctx.rdir)), rdir = ctx.rdir, now = function() return fake_now end }
    daemon.reconcile_once(ctx2)
    assert_eq(ctx2.st.busy_seconds, 112, "daemon-stopped interval must NOT count toward busy_seconds")
    assert_eq(#spawned, 1, "still no extra spawn after restart")

    -- Clear active_runs and wait 25000s idle -> waiting/idle time NOT counted!
    ctx2.st.active_runs = {}
    ctx2.st.tasks.T1.status = "waiting"
    ctx2.st.tasks.T1.waiting_human = true
    ctx2.st.waiting_human = true
    ctx2.st.waiting_kind = "spec_change"
    assert_true(state.save(ctx.rdir, ctx2.st))
    daemon.reconcile_once(ctx2)
    fake_now = fake_now + 25000
    daemon.reconcile_once(ctx2)
    assert_eq(ctx2.st.busy_seconds, 112, "idle/waiting time must NOT count toward busy_seconds")

    -- Synchronous test execution time IS counted into busy_seconds
    H.stub(verify, "run_shell_check", function(_cwd, _cmd, log_path)
      fake_now = fake_now + 35
      util.mkdir_p(util.dirname(log_path))
      util.atomic_write(log_path, "ok\n")
      return { ok = true, exit_code = 0, timed_out = false, output = "ok\n", signature = "ok", log_path = log_path }
    end)
    ctx2.st.waiting_human = false
    ctx2.st.waiting_kind = nil
    ctx2.st.tasks.T1.waiting_human = false
    ctx2.st.tasks.T1.waiting_kind = nil
    ctx2.st.tasks.T1.status = "working"
    ctx2.st.busy_seconds = 14380 -- 20s below 14400 before accept_cmd; 35s test pushes it to 14415 >= 14400!
    assert_true(state.save(ctx.rdir, ctx2.st))

    daemon.handle_code_done(ctx2, { task_id = "T1", round = 1, role = "code_simple" })
    assert_eq(ctx2.st.busy_seconds, 14415, "test runtime added to busy_seconds")
    assert_eq(ctx2.st.waiting_human, true, "exceeding busy_seconds must stop at budget gate")
    assert_eq(ctx2.st.waiting_kind, "budget", "waiting_kind must be budget")
    assert_eq(table.concat(ctx2.st.waiting_options or {}, ","), "extend_budget,abort", "budget gate options must be extend_budget,abort")
    assert_eq(#spawned, 1, "review must NOT spawn once busy_seconds exceeds budget")
  end)

  -- 7. F053: extend_budget resumes blocked review or triage without re-running code, and supports multiple extensions
  test("failure_budget: extend_budget resumes blocked review and triage without re-coding, supports multiple extensions, menu synced", function()
    local tmp = H.tmpdir("wf-t4-extend")
    local ctx = make_worktree_fixture(tmp, "extend", {
      max_run_seconds = 1000,
      max_total_invocations = 5,
    })
    local spawned = stub_daemon_io()

    -- Part A: Review blocked by busy_seconds > 2x original (2200s vs 1000s) -> needs 2 extensions!
    ctx.st.busy_seconds = 2200
    ctx.st.total_invocations = 2
    ctx.st.tasks.T1.accept_cmd = "true"
    assert_true(state.save(ctx.rdir, ctx.st))

    daemon.handle_code_done(ctx, { task_id = "T1", round = 1, role = "code_simple" })
    assert_eq(ctx.st.waiting_human, true, "review blocked at budget gate")
    assert_eq(ctx.st.waiting_kind, "budget", "waiting_kind budget")
    assert_eq(ctx.st.tasks.T1.budget_blocked_run.phase, "review", "blocked phase recorded as review")
    assert_eq(#spawned, 0, "no pane spawned while over budget")

    -- Verify rex/init.lua resolve menu & gate alert offer extend_budget when waiting_kind == "budget"
    local captured_actions = {}
    H.stub(rex, "action", function(def) captured_actions[def.name] = def end)
    local load_init = assert(loadfile(util.join_path(H.REPO_ROOT, "rex", "init.lua")))
    load_init()
    assert_true(captured_actions.wf_resolve_gate ~= nil, "wf_resolve_gate registered")
    assert_true(captured_actions.wf_gate_alert ~= nil, "wf_gate_alert registered")
    local picked_items = nil
    H.stub(rex, "ui", {
      pick = function(opts)
        picked_items = opts.items
        return nil
      end,
    })
    captured_actions.wf_resolve_gate.run({}, { run_dir = ctx.rdir })
    assert_true(type(picked_items) == "table" and #picked_items == 2, "budget resolve menu has 2 items")
    assert_eq(picked_items[1].id, "extend_budget", "budget resolve menu item 1 is extend_budget")
    assert_eq(picked_items[2].id, "abort", "budget resolve menu item 2 is abort")

    picked_items = nil
    captured_actions.wf_gate_alert.run({}, { run_dir = ctx.rdir })
    assert_true(type(picked_items) == "table" and picked_items[1].id == "extend_budget", "budget gate alert highlights extend_budget")

    -- Extension #1: +1000s (effective 2000s) & +5 inv (effective 10) -> still < 2200s!
    local ext1 = run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "extend_budget" })
    assert_eq(ext1.ok, true, "1st extend_budget ok")
    assert_eq(ext1.budget_bonus.seconds, 1000, "1st bonus seconds = 1000")
    assert_eq(ext1.budget_bonus.invocations, 5, "1st bonus invocations = 5")

    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_human, true, "still over budget after 1st extension (2200 >= 2000)")
    assert_eq(ctx.st.waiting_kind, "budget", "still budget gate")
    assert_eq(ctx.st.tasks.T1.budget_blocked_run.phase, "review", "blocked review preserved across re-block")
    assert_eq(#spawned, 0, "did not spawn code or review yet")
    assert_eq(ctx.st.tasks.T1.round, 1, "round stayed 1 (never re-coded)")

    -- Extension #2: +1000s (effective 3000s) & +5 inv (effective 15) -> now 2200 < 3000 -> review launches!
    local ext2 = run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "extend_budget" })
    assert_eq(ext2.ok, true, "2nd extend_budget ok")
    assert_eq(ext2.budget_bonus.seconds, 2000, "2nd bonus seconds = 2000")
    assert_eq(ext2.budget_bonus.invocations, 10, "2nd bonus invocations = 10")

    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_human, false, "budget gate cleared after 2nd extension")
    assert_eq(#spawned, 1, "review spawned")
    assert_eq(ctx.st.tasks.T1.status, "reviewing", "task resumed directly into reviewing")
    assert_eq(ctx.st.tasks.T1.round, 1, "round still 1 (did NOT re-run code)")
    local rev_rec = find_active_by_phase(ctx.st, "review")
    assert_true(rev_rec ~= nil and rev_rec.role == "review", "spawned run is review")

    -- Part B: Now hit total_invocations limit (15/15) right before triage -> extend_budget resumes triage directly!
    ctx.st.active_runs = {}
    ctx.st.total_invocations = 15
    assert_true(state.save(ctx.rdir, ctx.st))

    local rev_data = H.sample_review({
      findings = {
        { id = "F1", severity = "major", location = "src/app.lua:1", issue = "needs fix", suggestion = "fix it" },
      },
    })
    daemon.handle_review_done(ctx, {
      task_id = "T1",
      role = "review",
      phase = "review",
      round = 1,
      attempt = 1,
      cwd = ctx.wt_dir,
      prompt = rev_rec.prompt,
    }, { ok = true, structured = rev_data, text = rex.json.encode(rev_data) })

    assert_eq(ctx.st.waiting_human, true, "triage blocked by invocation budget")
    assert_eq(ctx.st.waiting_kind, "budget", "waiting_kind budget on triage")
    assert_eq(ctx.st.tasks.T1.budget_blocked_run.phase, "triage", "blocked phase recorded as triage")
    assert_eq(#spawned, 1, "triage not spawned yet")

    -- Extension #3: +5 invocations (effective 20) & +1000s (effective 4000s) -> triage launches directly
    -- even after a simulated daemon restart (fresh ctx loaded from disk)!
    local ext3 = run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "extend_budget" })
    assert_eq(ext3.ok, true, "3rd extend_budget ok")
    assert_eq(ext3.budget_bonus.invocations, 15, "3rd bonus invocations = 15")
    assert_eq(ext3.budget_bonus.seconds, 3000, "3rd bonus seconds = 3000")

    local restarted_ctx = { cfg = ctx.cfg, st = assert(state.load(ctx.rdir)), rdir = ctx.rdir }
    daemon.reconcile_once(restarted_ctx)
    assert_eq(restarted_ctx.st.waiting_human, false, "triage budget gate cleared after restart")
    assert_eq(#spawned, 2, "triage spawned after restart")
    assert_eq(restarted_ctx.st.tasks.T1.status, "triaging", "task resumed directly into triaging")
    assert_eq(restarted_ctx.st.tasks.T1.round, 1, "round still 1 (did NOT re-run code or review)")
    local tri_rec = find_active_by_phase(restarted_ctx.st, "triage")
    assert_true(tri_rec ~= nil and tri_rec.role == "triage", "spawned run is triage")
  end)

  -- 8. F067: CR with 4 empty lists + multiline/trailing-space reason AND summary output have zero trailing whitespace
  test("failure_budget: CR empty lists render '无' with single-line reason and no trailing whitespace; summary strips trailing whitespace", function()
    local tmp = H.tmpdir("wf-t4-ws")
    local ctx = make_worktree_fixture(tmp, "ws")
    stub_daemon_io()

    -- Submit CR with empty impacted lists and dirty multiline reason
    local cr_res = run_main_cmd(ctx.iso_repo, {
      cmd = "cr",
      run_dir = ctx.rdir,
      reason = "调整上限为 6   \n并补充旧测试说明\t  \r\n",
      impacted = "",
    })
    assert_eq(cr_res.ok, true, "cr command succeeded")
    assert_true(util.file_exists(cr_res.path), "CR file created")

    local cr_text = util.read_file(cr_res.path) or ""
    assert_true(cr_text:find("- Reason: 调整上限为 6 并补充旧测试说明\n", 1, true) ~= nil, "reason compressed to single clean line: " .. cr_text)
    assert_true(cr_text:find("- Completed affected (create follow-up task): 无\n", 1, true) ~= nil, "completed empty -> 无")
    assert_true(cr_text:find("- Active affected (choose wait vs abort): 无\n", 1, true) ~= nil, "active empty -> 无")
    assert_true(cr_text:find("- Pending affected (update brief before dispatch): 无\n", 1, true) ~= nil, "pending empty -> 无")
    assert_true(cr_text:find("- Transitive downstream: 无", 1, true) ~= nil, "downstream empty -> 无")

    for i, line in ipairs(util.split_lines(cr_text)) do
      assert_eq(line:match("[ \t]+$"), nil, "CR line " .. i .. " must have no trailing whitespace: " .. string.format("%q", line))
    end

    -- Verify CR file passes real `git diff --cached --check` inside clone_dir
    local add_cr = rex.exec({ "git", "add", cr_res.path }, { cwd = ctx.clone_dir })
    assert_true(add_cr and add_cr.ok, "git add CR failed: " .. tostring(add_cr and add_cr.stderr))
    local chk_cr = rex.exec({ "git", "diff", "--cached", "--check" }, { cwd = ctx.clone_dir })
    assert_true(chk_cr and chk_cr.ok, "CR failed git diff --cached --check: " .. tostring(chk_cr and (chk_cr.stdout .. chk_cr.stderr)))
    -- Reset index before testing summary commit
    local rst = rex.exec({ "git", "reset", "HEAD", "--", cr_res.path }, { cwd = ctx.clone_dir })
    assert_true(rst and rst.ok, "git reset CR")

    -- Summary with trailing spaces, tabs, CRLF, and trailing blank lines
    local dirty_summary = "# Acceptance Summary   \r\n\r\n- T1: done\t  \n- Notes: clean   \n\n\n"
    daemon.handle_summary_done(ctx, { ok = true, text = dirty_summary })

    local sum_clone = util.join_path(ctx.clone_dir, ctx.st.docs_dir, "03-summary.md")
    local sum_archive = util.join_path(ctx.rdir, "03-summary.md")
    for _, spath in ipairs({ sum_clone, sum_archive }) do
      local body = util.read_file(spath) or ""
      assert_true(body ~= "", "summary written to " .. spath)
      assert_eq(body:find("\r", 1, true), nil, "summary has no CR bytes: " .. spath)
      for i, line in ipairs(util.split_lines(body)) do
        assert_eq(line:match("[ \t]+$"), nil, spath .. " line " .. i .. " has trailing whitespace")
      end
      assert_true(util.ends_with(body, "\n") and not util.ends_with(body, "\n\n"), "summary ends with single newline")
    end

    -- Verify committed summary in clone_dir passes `git diff --check HEAD~1..HEAD`
    local chk_sum = rex.exec({ "git", "diff", "--check", "HEAD~1..HEAD" }, { cwd = ctx.clone_dir })
    assert_true(chk_sum and chk_sum.ok, "committed summary failed git diff --check: " .. tostring(chk_sum and (chk_sum.stdout .. chk_sum.stderr)))
  end)

  -- 9. F1 + F2 regression: parameterized test IDs, >8 failures, order invariance, and spaced PASSED lines
  test("failure_budget: error_signature preserves parameterized IDs, >8 failures, order invariance, and ignores spaced PASSED lines", function()
    -- F1a: Parameterized IDs with durations, percentages, case differences, and >200-byte length must NOT collide
    local p_1s = "tests/test_timing.py::test_delay[1s] FAILED [ 50%]\nFAILED tests/test_timing.py::test_delay[1s] - AssertionError: mismatch"
    local p_2s = "tests/test_timing.py::test_delay[2s] FAILED [ 50%]\nFAILED tests/test_timing.py::test_delay[2s] - AssertionError: mismatch"
    assert_true(util.error_signature(p_1s) ~= util.error_signature(p_2s), "test_delay[1s] and test_delay[2s] must produce different signatures")

    local p_pct1 = "tests/test_ratio.py::test_pct[10%] FAILED [ 50%]\nFAILED tests/test_ratio.py::test_pct[10%] - AssertionError: mismatch"
    local p_pct2 = "tests/test_ratio.py::test_pct[20%] FAILED [ 50%]\nFAILED tests/test_ratio.py::test_pct[20%] - AssertionError: mismatch"
    assert_true(util.error_signature(p_pct1) ~= util.error_signature(p_pct2), "test_pct[10%] and test_pct[20%] must produce different signatures")

    local p_case1 = "tests/test_case.py::TestAlpha::test_CaseA FAILED [ 50%]"
    local p_case2 = "tests/test_case.py::TestAlpha::test_casea FAILED [ 50%]"
    assert_true(util.error_signature(p_case1) ~= util.error_signature(p_case2), "case differences in test IDs must produce different signatures")

    local long_prefix = "tests/test_long.py::test_param[" .. string.rep("x", 210)
    local p_long1 = long_prefix .. "_A] FAILED [ 50%]"
    local p_long2 = long_prefix .. "_B] FAILED [ 50%]"
    assert_true(util.error_signature(p_long1) ~= util.error_signature(p_long2), ">200-byte test IDs differing after byte 200 must differ")

    -- F1b: More than 8 failing tests (both verbose progress lines and short summary lines):
    --      changing only the 9th or 10th failing test MUST change signature
    local function build_n_failures(ids)
      local out = {}
      for i, id in ipairs(ids) do
        out[#out + 1] = string.format("tests/test_many.py::%s FAILED [%3d%%]", id, i * 5)
      end
      for _, id in ipairs(ids) do
        out[#out + 1] = string.format("FAILED tests/test_many.py::%s - AssertionError: failed %s", id, id)
      end
      out[#out + 1] = string.format("%d failed, 100 passed in 5.10s", #ids)
      return table.concat(out, "\n")
    end
    local ids_a = { "test_f01", "test_f02", "test_f03", "test_f04", "test_f05", "test_f06", "test_f07", "test_f08", "test_f09", "test_f10" }
    local ids_b = { "test_f01", "test_f02", "test_f03", "test_f04", "test_f05", "test_f06", "test_f07", "test_f08", "test_f09", "test_f11" }
    local ids_a_rev = { "test_f10", "test_f09", "test_f08", "test_f07", "test_f06", "test_f05", "test_f04", "test_f03", "test_f02", "test_f01" }
    assert_true(
      util.error_signature(build_n_failures(ids_a)) ~= util.error_signature(build_n_failures(ids_b)),
      "differing 10th failure must NOT be truncated or collide"
    )
    -- F1c: Same failing tests in different output order MUST produce identical signature
    assert_eq(
      util.error_signature(build_n_failures(ids_a)),
      util.error_signature(build_n_failures(ids_a_rev)),
      "reordering the exact same failing tests must produce the same signature"
    )

    -- F2: Parameterized PASSED/SKIPPED lines with spaces and 'error'/'fail' in path/param must NOT pollute signature or evade thrashing
    local base_fail = table.concat({
      "tests/test_limits.py::test_cap FAILED [ 50%]",
      "FAILED tests/test_limits.py::test_cap - AssertionError: cap exceeded",
      "1 failed, 50 passed in 2.10s",
    }, "\n")
    local with_spaced_pass = table.concat({
      "tests/test_error.py::test_input[bad value] PASSED [ 10%]",
      "tests/test_fail.py::test_error_case[fail with space] PASSED [ 20%]",
      "tests/test_error.py::test_skip[error param] SKIPPED (reason: error ignored) [ 30%]",
      "tests/test_limits.py::test_cap FAILED [ 60%]",
      "FAILED tests/test_limits.py::test_cap - AssertionError: cap exceeded",
      "1 failed, 52 passed, 1 skipped in 2.85s",
    }, "\n")
    assert_eq(
      util.error_signature(base_fail),
      util.error_signature(with_spaced_pass),
      "adding parameterized PASSED/SKIPPED lines with spaces and error/fail names must not change signature"
    )

    -- Also verify parameterized FAILED lines with spaces are distinct
    local spaced_fail_a = "tests/test_error.py::test_input[bad value A] FAILED [ 42%]\nFAILED tests/test_error.py::test_input[bad value A] - ValueError: invalid"
    local spaced_fail_b = "tests/test_error.py::test_input[bad value B] FAILED [ 42%]\nFAILED tests/test_error.py::test_input[bad value B] - ValueError: invalid"
    assert_true(
      util.error_signature(spaced_fail_a) ~= util.error_signature(spaced_fail_b),
      "different spaced parameterized FAILED tests must produce different signatures"
    )

    -- End-to-end thrash check: adding a spaced PASSED test with 'error' in its name still trips thrash on 2nd failure
    local task = { error_signatures = {} }
    local cfg_thr = { settings = { thrash_repeat_limit = 2 } }
    local t1, _ = verify.record_failure_and_check_thrash(task, util.error_signature(base_fail), cfg_thr)
    local t2, _ = verify.record_failure_and_check_thrash(task, util.error_signature(with_spaced_pass), cfg_thr)
    assert_eq(t1, false, "1st hit does not trip")
    assert_eq(t2, true, "2nd hit with added spaced error-named PASSED test must still trip thrashing")
  end)

  -- 10. F3 regression: crash/interruption during extend_budget resume must NOT lose triage/summary phase on restart
  test("failure_budget: interrupted budget-resume dispatch restarts directly into triage without re-verifying or re-reviewing", function()
    local tmp = H.tmpdir("wf-t4-f3-crash")
    local ctx = make_worktree_fixture(tmp, "f3crash", {
      max_run_seconds = 1000,
      max_total_invocations = 2,
    })
    local spawned = stub_daemon_io()

    -- Reach triage budget gate: total_invocations = 2/2 when review finishes with a finding
    ctx.st.total_invocations = 2
    assert_true(state.save(ctx.rdir, ctx.st))
    local rev_data = H.sample_review({
      findings = {
        { id = "F1", severity = "major", location = "src/app.lua:1", issue = "needs fix", suggestion = "fix it" },
      },
    })
    daemon.handle_review_done(ctx, {
      task_id = "T1",
      role = "review",
      phase = "review",
      round = 1,
      attempt = 1,
      cwd = ctx.wt_dir,
      prompt = "review prompt",
    }, { ok = true, structured = rev_data, text = rex.json.encode(rev_data) })

    assert_eq(ctx.st.waiting_human, true, "triage blocked at budget gate")
    assert_eq(ctx.st.tasks.T1.budget_blocked_run.phase, "triage", "budget_blocked_run records triage")

    -- User extends budget
    local ext = run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "extend_budget" })
    assert_eq(ext.ok, true, "extend_budget ok")

    -- Simulate crash/abort inside spawn_pane during budget resume (before active_runs is saved)
    local restore_crash = H.stub(rexc, "spawn_pane", function()
      error("simulated daemon crash during spawn_pane")
    end)
    local ok_crash = pcall(daemon.reconcile_once, ctx)
    restore_crash()
    assert_eq(ok_crash, false, "simulated crash raised error")

    -- Verify disk STILL retains budget_blocked_run so restart knows triage was pending!
    local disk_after_crash = assert(state.load(ctx.rdir))
    assert_true(disk_after_crash.tasks.T1.budget_blocked_run ~= nil, "budget_blocked_run must remain on disk after mid-resume crash")
    assert_eq(disk_after_crash.tasks.T1.budget_blocked_run.phase, "triage", "preserved blocked phase is still triage")
    assert_eq(next(disk_after_crash.active_runs or {}), nil, "no active_runs registered before crash")

    -- Restart daemon with a fresh ctx; spy on verify.run_shell_check to prove accept_cmd is NOT re-run
    local accept_calls = 0
    H.stub(verify, "run_shell_check", function()
      accept_calls = accept_calls + 1
      return { ok = true, exit_code = 0, timed_out = false, output = "ok\n", signature = "ok" }
    end)
    local restarted_ctx = { cfg = ctx.cfg, st = disk_after_crash, rdir = ctx.rdir }
    daemon.reconcile_once(restarted_ctx)

    assert_eq(accept_calls, 0, "restart after mid-resume crash must NOT re-run accept_cmd")
    assert_eq(#spawned, 1, "exactly one run spawned after restart")
    assert_eq(restarted_ctx.st.tasks.T1.status, "triaging", "task resumed directly into triaging")
    assert_eq(restarted_ctx.st.tasks.T1.budget_blocked_run, nil, "budget_blocked_run cleared once active_runs registered")
    local tri_rec = find_active_by_phase(restarted_ctx.st, "triage")
    assert_true(tri_rec ~= nil and tri_rec.role == "triage", "spawned run is triage (not review or code)")
  end)

  -- 11. F4 regression: delayed tick uses meta.ended_at (no idle leakage) and union avoids double-counting with sync tests
  test("failure_budget: delayed tick truncates busy_seconds at meta.ended_at and avoids double-counting with sync tests", function()
    local tmp = H.tmpdir("wf-t4-f4-clock")
    local ctx = make_worktree_fixture(tmp, "f4clock", {
      max_run_seconds = 500,
      max_total_invocations = 40,
    })
    stub_daemon_io()

    local fake_now = 100
    ctx.now = function() return fake_now end
    ctx.st.busy_seconds = 0
    ctx.st.tasks.T1.status = "pending"
    ctx.st.tasks.T1.round = 0
    assert_true(state.save(ctx.rdir, ctx.st))

    -- Tick at t=100 dispatches T1 code run (started_epoch = 100)
    daemon.reconcile_once(ctx)
    local code_rec = find_active_by_phase(ctx.st, "code")
    assert_true(code_rec ~= nil, "code run spawned at t=100")
    assert_eq(code_rec.started_epoch, 100, "started_epoch is 100")

    -- T1 finishes at t=101 and writes meta.json with ended_at=101 (plus empty log & result)
    util.mkdir_p(util.dirname(code_rec.log_path))
    assert_true(util.atomic_write(code_rec.log_path, "done\n"))
    assert_true(util.atomic_write(util.join_path(ctx.tdir, "result-1.md"), "# Done\n"))
    assert_true(util.write_json(code_rec.meta_path, {
      status = "done",
      role = code_rec.role,
      task_id = "T1",
      exit_code = 0,
      timed_out = false,
      interrupted = false,
      started_at = 100,
      ended_at = 101,
      duration_seconds = 1,
      log_path = code_rec.log_path,
    }, true))

    -- Stub accept_cmd to take 4s when handle_code_done runs at t=1000..1004
    H.stub(verify, "run_shell_check", function(_cwd, _cmd, log_path)
      fake_now = fake_now + 4
      util.mkdir_p(util.dirname(log_path))
      util.atomic_write(log_path, "ok\n")
      return { ok = true, exit_code = 0, timed_out = false, output = "ok\n", signature = "ok", log_path = log_path }
    end)

    -- Next tick is delayed until t=1000 (899s of idle/sleep after ended_at=101!)
    fake_now = 1000
    daemon.reconcile_once(ctx)

    -- busy_seconds must be 1s (code [100,101]) + 4s (accept_cmd [1000,1004]) = 5s, NOT 904s!
    assert_eq(ctx.st.busy_seconds, 5, "delayed tick must only count active [100,101] + test [1000,1004], not 899s idle")
    assert_eq(ctx.st.waiting_human, false, "must NOT falsely hit 500s budget gate after delayed tick")
    local rev_rec = find_active_by_phase(ctx.st, "review")
    assert_true(rev_rec ~= nil, "review spawned normally at t=1004")

    -- Overlap test: add a 2nd concurrent run at t=1004; T1-review finishes at t=1010 while T2 keeps running.
    -- Tick at t=1020 runs a 15s sync check [1020,1035], then next tick at t=1045 -> union across [1004,1045] = 41s!
    ctx.st.active_runs["T2:code:1:1004"] = {
      run_key = "T2:code:1:1004",
      task_id = "T2",
      role = "code_simple",
      phase = "code",
      round = 1,
      block_id = "blk-t2",
      meta_path = util.join_path(ctx.rdir, "tasks", "T2", "meta-code_simple-r1.json"),
      started_epoch = 1004,
    }
    H.stub(rexc, "list_blocks", function()
      return { { block_id = "blk-t2" } }
    end)
    assert_true(util.atomic_write(rev_rec.log_path, rex.json.encode(H.sample_review({ verdict = "pass", findings = {} }))))
    assert_true(util.write_json(rev_rec.meta_path, {
      status = "done",
      role = "review",
      task_id = "T1",
      exit_code = 0,
      timed_out = false,
      interrupted = false,
      started_at = 1004,
      ended_at = 1010,
      duration_seconds = 6,
      log_path = rev_rec.log_path,
    }, true))
    -- Trigger a 15s merge retest inside finish_and_merge_task during t=1020..1035
    ctx.st.tasks.T1.needs_merge_test = true
    assert_true(util.write_file(util.join_path(ctx.wt_dir, "src/app.lua"), "return 99\n"))
    ctx.st.tasks.T1.reviewed_tree = nil
    local cand = assert(git.candidate_tree(ctx.wt_dir, ctx.st.tasks.T1.base_sha))
    ctx.st.tasks.T1.reviewed_tree = cand.tree
    H.stub(verify, "run_shell_check", function(_cwd, _cmd, log_path)
      fake_now = fake_now + 15
      util.mkdir_p(util.dirname(log_path))
      util.atomic_write(log_path, "ok\n")
      return { ok = true, exit_code = 0, timed_out = false, output = "ok\n", signature = "ok", log_path = log_path }
    end)

    fake_now = 1020
    daemon.reconcile_once(ctx)
    -- At t=1035: [1004,1020] (16s union of T1-rev + T2) + [1020,1035] (15s sync merge test) = 31s -> total 5 + 31 = 36s
    assert_eq(ctx.st.busy_seconds, 36, "overlapping run + sync test must not double-count [1020,1035]")

    fake_now = 1045
    daemon.reconcile_once(ctx)
    -- Next tick adds only [1035,1045] = 10s -> total 46s (5 + 41s exact wall-clock union of [1004,1045])
    assert_eq(ctx.st.busy_seconds, 46, "subsequent tick must resume after sync test end without double-counting")
  end)

  -- 12. F5 regression: same-round retry and quota fallback archive stale result-N.md; verify-only paths still read valid result
  test("failure_budget: same-round retry isolates stale result-N.md with NEEDS_SPEC_CHANGE while verify-only re-entry preserves it", function()
    local tmp = H.tmpdir("wf-t4-f5-retry")
    local ctx = make_worktree_fixture(tmp, "f5retry")
    local spawned = stub_daemon_io()

    -- Attempt 1 of round 1 wrote a stale NEEDS_SPEC_CHANGE into result-1.md and hit a waiting gate
    util.mkdir_p(ctx.tdir)
    local res1_path = util.join_path(ctx.tdir, "result-1.md")
    local stale_note = "旧尝试遗留的 NEEDS_SPEC_CHANGE 提示"
    assert_true(util.atomic_write(res1_path, "# Attempt 1\nNEEDS_SPEC_CHANGE: " .. stale_note .. "\n"))
    ctx.st.tasks.T1.status = "waiting"
    ctx.st.tasks.T1.waiting_human = true
    ctx.st.tasks.T1.waiting_kind = "error"
    ctx.st.waiting_human = true
    ctx.st.waiting_kind = "error"
    assert_true(state.save(ctx.rdir, ctx.st))

    -- User runs manual retry (keeps same round=1 after dispatch_code increments 0 -> 1)
    local ret = run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "retry", task_id = "T1" })
    assert_eq(ret.ok, true, "retry command ok")

    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.tasks.T1.round, 1, "retry re-dispatched round 1")
    assert_eq(#spawned, 1, "new coding attempt spawned for round 1")
    assert_eq(util.file_exists(res1_path), false, "stale result-1.md must be archived away before new coding attempt")
    assert_eq(util.file_exists(util.join_path(ctx.tdir, "result-1.prev-1.md")), true, "stale result-1.md preserved as archived .prev-1.md")

    -- Case A: New attempt does NOT write result-1.md and accept_cmd FAILS -> must NOT freeze on stale NEEDS_SPEC_CHANGE!
    ctx.st.active_runs = {}
    ctx.st.tasks.T1.accept_cmd = "echo 'AssertionError: new failure' >&2; exit 1"
    assert_true(state.save(ctx.rdir, ctx.st))

    daemon.handle_code_done(ctx, { task_id = "T1", round = 1, role = "code_simple" })
    assert_eq(ctx.st.waiting_human, false, "must NOT falsely freeze in spec_change from stale result-1.md")
    assert_eq(ctx.st.freeze_dispatch, false, "must NOT freeze dispatch")
    assert_eq(ctx.st.tasks.T1.round, 2, "proceeded to normal rework round 2")
    local saw_missing_warn = false
    for _, w in ipairs(ctx.st.warnings or {}) do
      if tostring(w):find("result file missing", 1, true) ~= nil then saw_missing_warn = true; break end
    end
    assert_true(saw_missing_warn, "missing result-1.md warning must be recorded on retry attempt without new result")

    -- Case B: Auto quota fallback (no_round_increment=true) on round 2 also isolates stale result-2.md when accept_cmd PASSES
    local res2_path = util.join_path(ctx.tdir, "result-2.md")
    assert_true(util.atomic_write(res2_path, "# Quota Attempt\nNEEDS_SPEC_CHANGE: " .. stale_note .. "\n"))
    ctx.st.warnings = {}
    local r2_run = find_active_by_phase(ctx.st, "code")
    assert_true(r2_run ~= nil, "round 2 active run exists")
    util.mkdir_p(util.dirname(r2_run.log_path))
    assert_true(util.atomic_write(r2_run.log_path, "rate limit exceeded, try again later\n"))
    ctx.cfg.settings.auto_fallback_on_quota = true
    daemon.handle_run_finished(ctx, r2_run.run_key, { status = "error", exit_code = 1 })

    assert_eq(ctx.st.tasks.T1.round, 2, "quota fallback stayed on round 2")
    assert_eq(util.file_exists(res2_path), false, "quota fallback archived stale result-2.md")
    assert_eq(util.file_exists(util.join_path(ctx.tdir, "result-2.prev-1.md")), true, "stale result-2.md archived as .prev-1.md")

    -- Fallback attempt succeeds without writing result-2.md -> review prompt must NOT contain stale note, MUST warn missing result
    ctx.st.active_runs = {}
    assert_true(util.write_file(util.join_path(ctx.wt_dir, "src/app.lua"), "return 7\n"))
    ctx.st.tasks.T1.accept_cmd = "true"
    assert_true(state.save(ctx.rdir, ctx.st))
    daemon.handle_code_done(ctx, { task_id = "T1", round = 2, role = "code_simple" })

    local rev_r2 = find_active_by_phase(ctx.st, "review")
    assert_true(rev_r2 ~= nil, "review spawned for round 2")
    assert_eq(tostring(rev_r2.prompt):find(stale_note, 1, true), nil, "review prompt must NOT inherit stale NEEDS_SPEC_CHANGE")
    assert_true(tostring(rev_r2.prompt):find("result file missing", 1, true) ~= nil, "review prompt must warn about missing result-2.md")

    -- Case C: Verify-only re-entry (e.g. verifying orphan recovery / escalate_done) preserves and reads valid result-2.md
    local fresh_note = "本次有效结果中的真实规格提示"
    assert_true(util.atomic_write(res2_path, "# Valid Result 2\nNEEDS_SPEC_CHANGE: " .. fresh_note .. "\n"))
    ctx.st.active_runs = {}
    ctx.st.tasks.T1.status = "verifying"
    assert_true(state.save(ctx.rdir, ctx.st))
    daemon.reconcile_once(ctx)
    assert_eq(util.file_exists(res2_path), true, "verify-only orphan recovery must NOT archive result-2.md")
    local rev_recovered = find_active_by_phase(ctx.st, "review")
    assert_true(rev_recovered ~= nil and tostring(rev_recovered.prompt):find(fresh_note, 1, true) ~= nil, "verify-only re-entry still reads current valid result-2.md")
  end)

  -- 13. Round 3 F1 + F2 regression: Failed/FAIL plain errors & Go summary timing normalize cleanly,
  --     and traceback line-number shifts from adding earlier passing tests do NOT defeat thrashing detection.
  test("failure_budget: Failed/FAIL plain errors and Go timing normalize; shifted traceback line numbers still trip thrash", function()
    -- F1a: Plain errors starting with Failed / FAILED / FAIL: differing only by duration MUST match
    assert_eq(
      util.error_signature("Failed to connect after 1.2s"),
      util.error_signature("Failed to connect after 2.5s"),
      "plain Failed-prefixed errors differing only in duration must match"
    )
    assert_eq(
      util.error_signature("FAILED to reach upstream after 120ms"),
      util.error_signature("FAILED to reach upstream after 450ms"),
      "uppercase FAILED plain error without pytest nodeid must normalize duration"
    )
    assert_eq(
      util.error_signature("FAIL: socket timeout after 1.2s"),
      util.error_signature("FAIL: socket timeout after 2.5s"),
      "FAIL:-prefixed plain error must normalize duration"
    )
    assert_true(
      util.error_signature("Failed to connect after 1.2s") ~= util.error_signature("Failed to parse config after 1.2s"),
      "different Failed-prefixed plain errors must still differ"
    )

    -- F1b: Go test package timing summary lines (`FAIL\t<pkg>\t0.123s`) normalize/filter duration
    local go_out_1 = table.concat({
      "--- PASS: TestHealth (0.00s)",
      "--- FAIL: TestAuth (0.01s)",
      "    auth_test.go:42: expected 200, got 401",
      "FAIL",
      "FAIL\tgithub.com/example/service/auth\t0.123s",
    }, "\n")
    local go_out_2 = table.concat({
      "--- PASS: TestHealth (0.00s)",
      "--- PASS: TestNewCase (0.00s)",
      "--- FAIL: TestAuth (0.09s)",
      "    auth_test.go:58: expected 200, got 401",
      "FAIL",
      "FAIL\tgithub.com/example/service/auth\t0.876s",
    }, "\n")
    local go_out_diff = table.concat({
      "--- FAIL: TestBilling (0.01s)",
      "FAIL",
      "FAIL\tgithub.com/example/service/auth\t0.123s",
    }, "\n")
    assert_eq(util.error_signature(go_out_1), util.error_signature(go_out_2), "Go test output with same failing test and differing timing must match")
    assert_true(util.error_signature(go_out_1) ~= util.error_signature(go_out_diff), "different Go failing tests must differ")
    assert_eq(
      util.error_signature("FAIL\tgithub.com/example/pkg\t0.123s"),
      util.error_signature("FAIL\tgithub.com/example/pkg\t0.456s"),
      "standalone Go package FAIL timing summary must normalize duration"
    )
    assert_true(
      util.error_signature("FAIL\tgithub.com/example/pkgA\t0.123s") ~= util.error_signature("FAIL\tgithub.com/example/pkgB\t0.123s"),
      "different Go packages in FAIL timing summary must differ"
    )

    -- F2a: Adding passing tests above a failing pytest test shifts traceback line numbers (40 -> 53, 12 -> 25)
    --      Signature MUST remain identical and trip thrashing on the 2nd hit!
    local eq_bar = string.rep("=", 18)
    local py_shift_1 = table.concat({
      "tests/test_api.py::test_create_order FAILED [ 50%]",
      eq_bar .. " FAILURES " .. eq_bar,
      "___ test_create_order ___",
      "tests/test_api.py:40: in test_create_order",
      "    assert resp.status == 201",
      "E   AssertionError: assert 500 == 201",
      "tests/test_api.py:40: AssertionError",
      "src/error_handler.py:12: in handle_error",
      eq_bar .. " short test summary info " .. eq_bar,
      "FAILED tests/test_api.py::test_create_order - AssertionError: assert 500 == 201",
      eq_bar .. " 1 failed, 10 passed in 1.20s " .. eq_bar,
    }, "\n")
    local py_shift_2 = table.concat({
      "tests/test_api.py::test_added_passing_case PASSED [ 25%]",
      "tests/test_api.py::test_create_order FAILED [ 75%]",
      eq_bar .. " FAILURES " .. eq_bar,
      "___ test_create_order ___",
      "tests/test_api.py:53: in test_create_order",
      "    assert resp.status == 201",
      "E   AssertionError: assert 500 == 201",
      "tests/test_api.py:53: AssertionError",
      "src/error_handler.py:25: in handle_error",
      eq_bar .. " short test summary info " .. eq_bar,
      "FAILED tests/test_api.py::test_create_order - AssertionError: assert 500 == 201",
      eq_bar .. " 1 failed, 11 passed in 1.85s " .. eq_bar,
    }, "\n")
    local s_shift_1 = util.error_signature(py_shift_1)
    local s_shift_2 = util.error_signature(py_shift_2)
    assert_eq(s_shift_1, s_shift_2, "shifted traceback line numbers for identical failing pytest test must produce identical signature")

    local task_thr = { error_signatures = {} }
    local cfg_thr = { settings = { thrash_repeat_limit = 2 } }
    local hit1 = verify.record_failure_and_check_thrash(task_thr, s_shift_1, cfg_thr)
    local hit2 = verify.record_failure_and_check_thrash(task_thr, s_shift_2, cfg_thr)
    assert_eq(hit1, false, "1st shifted failure does not trip")
    assert_eq(hit2, true, "2nd failure with shifted line numbers must trip thrashing")

    -- F2b: Plain traceback without test runner also strips volatile file:line and "line N" numbers
    local tb_1 = table.concat({
      'Traceback (most recent call last):',
      '  File "tests/test_api.py", line 40, in test_create_order',
      'tests/test_api.py:40: AssertionError: expected 201',
    }, "\n")
    local tb_2 = table.concat({
      'Traceback (most recent call last):',
      '  File "tests/test_api.py", line 53, in test_create_order',
      'tests/test_api.py:53: AssertionError: expected 201',
    }, "\n")
    assert_eq(util.error_signature(tb_1), util.error_signature(tb_2), "plain tracebacks differing only by line numbers must match")
  end)

  -- 14. Round 3 F3 regression: parallel active model time during pre-test patch/git overhead [100,110]
  --     must NOT be dropped when sync test runs [110,120] and advances _last_busy_epoch.
  test("failure_budget: parallel model time during pre-test git/patch gap is fully counted via interval union", function()
    local tmp = H.tmpdir("wf-t4-r3-f3-gap")
    local ctx = make_worktree_fixture(tmp, "r3f3gap", {
      max_run_seconds = 500,
      max_total_invocations = 40,
    })
    stub_daemon_io()

    local fake_now = 90
    ctx.now = function() return fake_now end
    ctx.st.busy_seconds = 0
    ctx.st.tasks.T1.status = "working"
    ctx.st.tasks.T1.round = 1
    ctx.st.tasks.T1.accept_cmd = "true"
    util.mkdir_p(ctx.tdir)
    assert_true(util.atomic_write(util.join_path(ctx.tdir, "result-1.md"), "# Done\n"))

    -- Register T1 (finished at t=100) and parallel T2 (running continuously from t=90 past t=130)
    local t1_log = util.join_path(ctx.tdir, "logs", "code_simple-r1.log")
    local t1_meta = util.join_path(ctx.tdir, "meta-code_simple-r1.json")
    util.mkdir_p(util.dirname(t1_log))
    assert_true(util.atomic_write(t1_log, "done\n"))
    assert_true(util.write_json(t1_meta, {
      status = "done",
      role = "code_simple",
      task_id = "T1",
      exit_code = 0,
      started_at = 90,
      ended_at = 100,
      duration_seconds = 10,
      log_path = t1_log,
    }, true))

    ctx.st.active_runs = {
      ["T1:code:1:90"] = {
        run_key = "T1:code:1:90",
        task_id = "T1",
        role = "code_simple",
        phase = "code",
        round = 1,
        block_id = "blk-t1",
        meta_path = t1_meta,
        log_path = t1_log,
        started_epoch = 90,
      },
      ["T2:code:1:90"] = {
        run_key = "T2:code:1:90",
        task_id = "T2",
        role = "code_simple",
        phase = "code",
        round = 1,
        block_id = "blk-t2",
        meta_path = util.join_path(ctx.rdir, "tasks", "T2", "meta-code_simple-r1.json"),
        started_epoch = 90,
      },
    }
    ctx._last_busy_epoch = 90
    assert_true(state.save(ctx.rdir, ctx.st))

    H.stub(rexc, "list_blocks", function()
      return { { block_id = "blk-t2" } }
    end)

    -- Simulate patch/git collection consuming 10s (100 -> 110) before accept_cmd starts!
    local real_collect = verify.collect_diff_and_scope
    local collect_calls = 0
    H.stub(verify, "collect_diff_and_scope", function(...)
      collect_calls = collect_calls + 1
      if collect_calls == 1 then
        fake_now = fake_now + 10 -- 100 -> 110 before sync accept_cmd
      end
      return real_collect(...)
    end)

    -- Simulate accept_cmd running 10s (110 -> 120)
    H.stub(verify, "run_shell_check", function(_cwd, _cmd, log_path)
      fake_now = fake_now + 10 -- 110 -> 120
      util.mkdir_p(util.dirname(log_path))
      util.atomic_write(log_path, "ok\n")
      return { ok = true, exit_code = 0, timed_out = false, output = "ok\n", signature = "ok", log_path = log_path }
    end)

    -- Tick at t=100: [90,100] (10s) + [100,120] union of T2 [100,120] & test [110,120] (20s) = 30s!
    fake_now = 100
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.busy_seconds, 30, "parallel T2 runtime during [100,110] git/patch gap must be counted (total 30s, not 20s)")

    -- Next tick at t=130 while T2 still runs: adds [120,130] = 10s -> total 40s exact over [90,130]
    fake_now = 130
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.busy_seconds, 40, "next tick at t=130 must bring exact union over [90,130] to 40s")

    -- Subcase: parallel T2 finishes at ended_at=135 during a [130,140] gap before a [140,150] sync test ->
    -- union of [130,135] (5s) + [140,150] (10s) = 15s (NOT 20s!), leaving [135,140] idle excluded.
    local t2_meta = ctx.st.active_runs["T2:code:1:90"].meta_path
    util.mkdir_p(util.dirname(t2_meta))
    assert_true(util.write_json(t2_meta, {
      status = "done",
      role = "code_simple",
      task_id = "T2",
      exit_code = 0,
      started_at = 90,
      ended_at = 135,
      duration_seconds = 45,
    }, true))
    -- Remove T1 review run so only T2 (ended at 135) is in active_runs during this check
    for k, rec in pairs(ctx.st.active_runs) do
      if rec.task_id ~= "T2" then ctx.st.active_runs[k] = nil end
    end
    ctx._last_busy_epoch = 130
    fake_now = 140 -- 10s gap after watermark 130 (T2 stopped at 135)
    collect_calls = 99 -- do not advance fake_now inside collect
    daemon.handle_code_done(ctx, { task_id = "T1", round = 1, role = "code_simple" })
    assert_eq(ctx.st.busy_seconds, 55, "union of ended parallel run [130,135] (5s) and sync test [140,150] (10s) must add exactly 15s")
  end)

  -- 15. Round 3 F4 regression: when extend_budget resume fails with spawn_pane returning (nil, err),
  --     resolve action=retry MUST preserve budget_blocked_run and retry review/triage/summary directly (no re-coding).
  test("failure_budget: spawn_pane returning nil during extend_budget resume preserves review/triage/summary on retry", function()
    local tmp = H.tmpdir("wf-t4-r3-f4-retry")
    local ctx = make_worktree_fixture(tmp, "r3f4retry", {
      max_run_seconds = 1000,
      max_total_invocations = 1,
    })
    local spawned = stub_daemon_io()

    -- Part A: Review blocked by budget -> extend_budget -> spawn_pane returns (nil, err) -> retry -> review launches!
    ctx.st.total_invocations = 1
    ctx.st.tasks.T1.accept_cmd = "true"
    assert_true(state.save(ctx.rdir, ctx.st))

    daemon.handle_code_done(ctx, { task_id = "T1", round = 1, role = "code_simple" })
    assert_eq(ctx.st.waiting_kind, "budget", "review hits budget gate")
    assert_eq(ctx.st.tasks.T1.budget_blocked_run.phase, "review", "blocked review saved")

    run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "extend_budget" })

    local fail_spawn = H.stub(rexc, "spawn_pane", function()
      return nil, "rex ipc temporarily unavailable"
    end)
    daemon.reconcile_once(ctx)
    fail_spawn()

    assert_eq(ctx.st.waiting_human, true, "spawn_pane nil,err enters waiting gate")
    assert_eq(ctx.st.waiting_kind, "error", "waiting_kind is error")
    assert_true(ctx.st.tasks.T1.budget_blocked_run ~= nil, "budget_blocked_run retained after spawn_pane error")
    assert_eq(ctx.st.tasks.T1.budget_blocked_run.phase, "review", "blocked phase still review")

    -- User resolves with action=retry
    local retry_rev = run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "retry", task_id = "T1" })
    assert_eq(retry_rev.ok, true, "retry after review spawn error ok")
    local disk_rev = assert(state.load(ctx.rdir))
    assert_true(disk_rev.tasks.T1.budget_blocked_run ~= nil, "retry must preserve task budget_blocked_run")
    assert_eq(disk_rev.tasks.T1.round, 1, "retry must NOT decrement round when resuming budget_blocked_run")
    assert_eq(disk_rev.tasks.T1.status, "waiting", "retry keeps non-pending status for 1d resume")

    local accept_calls = 0
    local restore_chk = H.stub(verify, "run_shell_check", function()
      accept_calls = accept_calls + 1
      return { ok = true, exit_code = 0, timed_out = false, output = "ok\n", signature = "ok" }
    end)
    daemon.reconcile_once(ctx)
    restore_chk()

    assert_eq(accept_calls, 0, "retry of blocked review must NOT re-run accept_cmd")
    assert_eq(#spawned, 1, "review spawned on retry")
    assert_eq(ctx.st.tasks.T1.status, "reviewing", "task resumed into reviewing")
    assert_eq(ctx.st.tasks.T1.round, 1, "round stayed 1 (did NOT re-code)")
    assert_true(find_active_by_phase(ctx.st, "review") ~= nil, "active run is review")

    -- Part B: Triage blocked by budget -> extend_budget -> spawn_pane returns (nil, err) -> retry -> triage launches!
    ctx.st.active_runs = {}
    ctx.st.total_invocations = 2 -- matches effective limit 2 (1 base + 1 bonus)
    assert_true(state.save(ctx.rdir, ctx.st))

    local rev_data = H.sample_review({
      findings = {
        { id = "F1", severity = "major", location = "src/app.lua:1", issue = "edge case", suggestion = "fix" },
      },
    })
    daemon.handle_review_done(ctx, {
      task_id = "T1",
      role = "review",
      phase = "review",
      round = 1,
      attempt = 1,
      cwd = ctx.wt_dir,
      prompt = "review prompt",
    }, { ok = true, structured = rev_data, text = rex.json.encode(rev_data) })
    assert_eq(ctx.st.waiting_kind, "budget", "triage hits budget gate")
    assert_eq(ctx.st.tasks.T1.budget_blocked_run.phase, "triage", "blocked triage saved")

    run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "extend_budget" })
    local fail_spawn2 = H.stub(rexc, "spawn_pane", function()
      return nil, "rex ipc temporarily unavailable"
    end)
    daemon.reconcile_once(ctx)
    fail_spawn2()
    assert_eq(ctx.st.waiting_kind, "error", "triage spawn error hits error gate")

    local retry_tri = run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "retry", task_id = "T1" })
    assert_eq(retry_tri.ok, true, "retry after triage spawn error ok")

    accept_calls = 0
    local restore_chk2 = H.stub(verify, "run_shell_check", function()
      accept_calls = accept_calls + 1
      return { ok = true, exit_code = 0, timed_out = false, output = "ok\n", signature = "ok" }
    end)
    daemon.reconcile_once(ctx)
    restore_chk2()

    assert_eq(accept_calls, 0, "retry of blocked triage must NOT re-run accept_cmd")
    assert_eq(#spawned, 2, "triage spawned on retry")
    assert_eq(ctx.st.tasks.T1.status, "triaging", "task resumed into triaging")
    assert_eq(ctx.st.tasks.T1.round, 1, "round stayed 1 (did NOT re-code or re-review)")
    assert_true(find_active_by_phase(ctx.st, "triage") ~= nil, "active run is triage")

    -- Part C: Run-level summary blocked by budget -> extend_budget -> spawn_pane nil,err -> retry -> summary launches!
    ctx.st.active_runs = {}
    ctx.st.tasks.T1.status = "done"
    ctx.st.stage = "working"
    ctx.st.total_invocations = 3 -- matches effective limit 3 (1 base + 2 bonus)
    assert_true(state.save(ctx.rdir, ctx.st))

    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.stage, "summary", "entered summary stage")
    assert_eq(ctx.st.waiting_kind, "budget", "summary hits budget gate")
    assert_true(ctx.st.budget_blocked_run ~= nil and ctx.st.budget_blocked_run.phase == "summary", "run-level blocked summary saved")

    run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "extend_budget" })
    local fail_spawn3 = H.stub(rexc, "spawn_pane", function()
      return nil, "rex ipc temporarily unavailable"
    end)
    daemon.reconcile_once(ctx)
    fail_spawn3()
    assert_eq(ctx.st.waiting_kind, "error", "summary spawn error hits error gate")

    local retry_sum = run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "retry" })
    assert_eq(retry_sum.ok, true, "retry after summary spawn error ok")
    local disk_sum = assert(state.load(ctx.rdir))
    assert_eq(disk_sum.stage, "summary", "retry preserves summary stage (does not revert to working)")
    assert_true(disk_sum.budget_blocked_run ~= nil, "retry preserves run-level budget_blocked_run")

    accept_calls = 0
    local restore_chk3 = H.stub(verify, "run_shell_check", function()
      accept_calls = accept_calls + 1
      return { ok = true, exit_code = 0, timed_out = false, output = "ok\n", signature = "ok" }
    end)
    daemon.reconcile_once(ctx)
    restore_chk3()

    assert_eq(accept_calls, 0, "retry of blocked summary must NOT re-run full acceptance test")
    assert_eq(#spawned, 3, "summary spawned on retry")
    assert_eq(ctx.st.stage, "summary", "stage stays summary")
    assert_true(find_active_by_phase(ctx.st, "summary") ~= nil, "active run is summary")
  end)

  -- 16. Round 3 F5 regression: stale result-N.md archive failure (rename + remove failure) must halt at error gate
  --     and refuse to dispatch coding with a dirty result file.
  test("failure_budget: stale result archive failure stops at error gate without dispatching dirty coding run", function()
    local tmp = H.tmpdir("wf-t4-r3-f5-arch")
    local ctx = make_worktree_fixture(tmp, "r3f5arch")
    local spawned = stub_daemon_io()

    util.mkdir_p(ctx.tdir)
    local res1_path = util.join_path(ctx.tdir, "result-1.md")
    assert_true(util.atomic_write(res1_path, "# Stale\nNEEDS_SPEC_CHANGE: stale notice that must never leak\n"))
    ctx.st.tasks.T1.status = "pending"
    ctx.st.tasks.T1.round = 0
    assert_true(state.save(ctx.rdir, ctx.st))

    -- Case 1: os.rename fails AND fallback os.remove fails for result-1.md (original file remains dirty on disk)
    local real_rename = os.rename
    local real_remove = os.remove
    H.stub(os, "rename", function(src, dst)
      if src == res1_path then
        return nil, "permission denied (simulated rename failure)"
      end
      return real_rename(src, dst)
    end)
    H.stub(os, "remove", function(p)
      if p == res1_path then
        return nil, "permission denied (simulated remove failure)"
      end
      return real_remove(p)
    end)

    daemon.reconcile_once(ctx)

    assert_eq(#spawned, 0, "must NOT spawn worker when stale result-1.md could not be removed")
    assert_eq(ctx.st.waiting_human, true, "archive failure must halt in waiting gate")
    assert_eq(ctx.st.waiting_kind, "error", "waiting_kind must be error")
    assert_eq(ctx.st.tasks.T1.status, "waiting", "task status must be waiting")
    assert_true(
      tostring(ctx.st.waiting_reason):find("failed to remove stale result", 1, true) ~= nil,
      "waiting_reason must explicitly report stale result removal failure: " .. tostring(ctx.st.waiting_reason)
    )
    assert_eq(util.file_exists(res1_path), true, "stale file still present (not falsely treated as clean)")

    -- Case 2: os.rename fails AND fallback copy (atomic_write) fails -> also halts in error gate
    local real_atomic_write = util.atomic_write
    H.stub(util, "atomic_write", function(path, content)
      if tostring(path):find("result%-1%.prev%-") then
        return nil, "disk full (simulated copy failure)"
      end
      return real_atomic_write(path, content)
    end)
    ctx.st.waiting_human = false
    ctx.st.waiting_kind = nil
    ctx.st.waiting_reason = nil
    ctx.st.tasks.T1.waiting_human = false
    ctx.st.tasks.T1.waiting_kind = nil
    ctx.st.tasks.T1.waiting_reason = nil
    ctx.st.tasks.T1.status = "pending"
    ctx.st.tasks.T1.round = 0
    assert_true(state.save(ctx.rdir, ctx.st))

    daemon.reconcile_once(ctx)
    assert_eq(#spawned, 0, "must NOT spawn worker when fallback archive copy fails")
    assert_eq(ctx.st.waiting_human, true, "copy failure must halt in waiting gate")
    assert_eq(ctx.st.waiting_kind, "error", "waiting_kind must be error on copy failure")
    assert_true(
      tostring(ctx.st.waiting_reason):find("copy failed", 1, true) ~= nil,
      "waiting_reason must explicitly report copy failure: " .. tostring(ctx.st.waiting_reason)
    )
  end)

  -- 17. Round 3 F1 regression: pre-dispatch budget check settles parallel active-run time accrued
  --     during post-accept patch collection (e.g. 99s -> +5s = 104s >= 100s) and blocks review dispatch.
  test("failure_budget: pre-dispatch budget settles parallel active time accrued during post-accept patch collection", function()
    local tmp = H.tmpdir("wf-t4-r3-f1-settle")
    local ctx = make_worktree_fixture(tmp, "r3f1settle", {
      max_run_seconds = 100,
      max_total_invocations = 40,
    })
    local spawned = stub_daemon_io()

    local fake_now = 90
    ctx.now = function() return fake_now end
    ctx.st.busy_seconds = 90
    ctx.st.tasks.T1.status = "working"
    ctx.st.tasks.T1.round = 1
    ctx.st.tasks.T1.accept_cmd = "true"
    util.mkdir_p(ctx.tdir)
    assert_true(util.atomic_write(util.join_path(ctx.tdir, "result-1.md"), "# Done\n"))
    assert_true(util.write_file(util.join_path(ctx.wt_dir, "src/app.lua"), "return 42\n"))

    -- T2 runs continuously in parallel from t=0 while T1 finishes accept_cmd at t=99
    local t2_meta = util.join_path(ctx.rdir, "tasks", "T2", "meta-code_simple-r1.json")
    ctx.st.active_runs = {
      ["T2:code:1:0"] = {
        run_key = "T2:code:1:0",
        task_id = "T2",
        role = "code_simple",
        phase = "code",
        round = 1,
        block_id = "blk-t2",
        meta_path = t2_meta,
        started_epoch = 0,
      },
    }
    ctx._last_busy_epoch = 90
    assert_true(state.save(ctx.rdir, ctx.st))

    H.stub(rexc, "list_blocks", function()
      return { { block_id = "blk-t2" } }
    end)

    -- accept_cmd takes 9s (90 -> 99): busy_seconds = 99 (still < 100)
    H.stub(verify, "run_shell_check", function(_cwd, _cmd, log_path)
      fake_now = fake_now + 9
      util.mkdir_p(util.dirname(log_path))
      util.atomic_write(log_path, "ok\n")
      return { ok = true, exit_code = 0, timed_out = false, output = "ok\n", signature = "ok", log_path = log_path }
    end)

    -- Post-accept collect_diff_and_scope (2nd call) takes 5s (99 -> 104) while T2 is still running!
    local real_collect = verify.collect_diff_and_scope
    local collect_calls = 0
    H.stub(verify, "collect_diff_and_scope", function(...)
      collect_calls = collect_calls + 1
      if collect_calls == 2 then
        fake_now = fake_now + 5 -- 99 -> 104
      end
      return real_collect(...)
    end)

    daemon.handle_code_done(ctx, { task_id = "T1", round = 1, role = "code_simple" })

    assert_eq(#spawned, 0, "review must NOT be dispatched when parallel T2 crossed 100s budget during post-accept patch collection")
    assert_eq(ctx.st.busy_seconds, 104, "busy_seconds settled to 104s before budget check")
    assert_eq(ctx.st.waiting_human, true, "must enter budget waiting gate")
    assert_eq(ctx.st.waiting_kind, "budget", "waiting_kind must be budget")
    assert_true(ctx.st.tasks.T1.budget_blocked_run ~= nil and ctx.st.tasks.T1.budget_blocked_run.phase == "review", "blocked review saved")
    assert_true(tostring(ctx.st.waiting_reason):find("104s/100s", 1, true) ~= nil, "budget reason reflects settled 104s/100s")

    -- Next tick at t=110 while T2 still runs: adds only [104,110] = 6s -> 110s (no double-counting)
    fake_now = 110
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.busy_seconds, 110, "subsequent tick must advance cleanly from settled watermark 104 -> 110")

    -- Subcase: when T2 ended at ended_at=102 before post-accept patch finished at t=105,
    -- pre-dispatch settlement truncates T2 at 102 (99 + 3 = 102s) instead of counting idle [102,105].
    local tmp2 = H.tmpdir("wf-t4-r3-f1-trunc")
    local ctx2 = make_worktree_fixture(tmp2, "r3f1trunc", {
      max_run_seconds = 105,
      max_total_invocations = 40,
    })
    local spawned2 = stub_daemon_io()
    local now2 = 90
    ctx2.now = function() return now2 end
    ctx2.st.busy_seconds = 90
    ctx2.st.tasks.T1.accept_cmd = "true"
    util.mkdir_p(ctx2.tdir)
    assert_true(util.atomic_write(util.join_path(ctx2.tdir, "result-1.md"), "# Done\n"))

    local t2_meta2 = util.join_path(ctx2.rdir, "tasks", "T2", "meta-code_simple-r1.json")
    util.mkdir_p(util.dirname(t2_meta2))
    assert_true(util.write_json(t2_meta2, {
      status = "done",
      role = "code_simple",
      task_id = "T2",
      exit_code = 0,
      started_at = 0,
      ended_at = 102,
      duration_seconds = 102,
    }, true))
    ctx2.st.active_runs = {
      ["T2:code:1:0"] = {
        run_key = "T2:code:1:0",
        task_id = "T2",
        role = "code_simple",
        phase = "code",
        round = 1,
        block_id = "blk-t2-2",
        meta_path = t2_meta2,
        started_epoch = 0,
      },
    }
    ctx2._last_busy_epoch = 90
    assert_true(state.save(ctx2.rdir, ctx2.st))

    H.stub(verify, "run_shell_check", function(_cwd, _cmd, log_path)
      now2 = now2 + 9 -- 90 -> 99
      util.mkdir_p(util.dirname(log_path))
      util.atomic_write(log_path, "ok\n")
      return { ok = true, exit_code = 0, timed_out = false, output = "ok\n", signature = "ok", log_path = log_path }
    end)
    local collect_calls2 = 0
    H.stub(verify, "collect_diff_and_scope", function(...)
      collect_calls2 = collect_calls2 + 1
      if collect_calls2 == 2 then
        now2 = now2 + 8 -- 99 -> 107 (T2 ended at 102, so only [99,102]=3s active -> 102 < 105!)
      end
      return real_collect(...)
    end)

    daemon.handle_code_done(ctx2, { task_id = "T1", round = 1, role = "code_simple" })
    assert_eq(ctx2.st.busy_seconds, 102, "ended parallel run must truncate at meta.ended_at=102 (99+3=102, not 107)")
    assert_eq(#spawned2, 1, "review allowed since truncated busy_seconds 102 < 105 budget")
  end)

  -- 18. Round 3 F2 regression: interactive escalate after failed budget-resume clears stale budget_blocked_run;
  --     exiting escalate runs verify + ONE new review and NEVER resurrects the stale blocked triage.
  test("failure_budget: escalate after failed budget-resume clears stale budget_blocked_run and spawns only new review", function()
    local tmp = H.tmpdir("wf-t4-r3-f2-esc")
    local ctx = make_worktree_fixture(tmp, "r3f2esc", {
      max_run_seconds = 1000,
      max_total_invocations = 1,
    })
    local spawned = stub_daemon_io()

    -- Step 1: Review finishes with a finding; triage hits invocation budget (1/1)
    ctx.st.total_invocations = 1
    ctx.st.tasks.T1.accept_cmd = "true"
    util.mkdir_p(ctx.tdir)
    assert_true(util.atomic_write(util.join_path(ctx.tdir, "result-1.md"), "# R1\n"))
    assert_true(state.save(ctx.rdir, ctx.st))

    local rev_data = H.sample_review({
      findings = {
        { id = "F1", severity = "major", location = "src/app.lua:1", issue = "missing check", suggestion = "add check" },
      },
    })
    daemon.handle_review_done(ctx, {
      task_id = "T1",
      role = "review",
      phase = "review",
      round = 1,
      attempt = 1,
      cwd = ctx.wt_dir,
      prompt = "review prompt",
    }, { ok = true, structured = rev_data, text = rex.json.encode(rev_data) })

    assert_eq(ctx.st.waiting_kind, "budget", "triage blocked at budget gate")
    assert_true(ctx.st.tasks.T1.budget_blocked_run ~= nil and ctx.st.tasks.T1.budget_blocked_run.phase == "triage", "blocked triage saved")

    -- Step 2: extend_budget (+1 invocation -> limit 2), then resume fails with spawn_pane error -> error gate
    run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "extend_budget" })
    local fail_spawn = H.stub(rexc, "spawn_pane", function()
      return nil, "rex ipc temporary error"
    end)
    daemon.reconcile_once(ctx)
    fail_spawn()

    assert_eq(ctx.st.waiting_human, true, "failed resume enters error gate")
    assert_eq(ctx.st.waiting_kind, "error", "waiting_kind is error")
    assert_true(ctx.st.tasks.T1.budget_blocked_run ~= nil and ctx.st.tasks.T1.budget_blocked_run.phase == "triage", "stale triage budget_blocked_run still stored on error gate")

    -- Step 3: User chooses interactive escalate on the error gate
    local esc_res = run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "escalate", task_id = "T1" })
    assert_eq(esc_res.ok, true, "escalate succeeded")
    local disk_after_esc = assert(state.load(ctx.rdir))
    assert_eq(disk_after_esc.tasks.T1.budget_blocked_run, nil, "escalate must clear stale budget_blocked_run on disk")
    assert_eq(disk_after_esc.tasks.T1.escalated_block_id, esc_res.block_id, "escalated_block_id saved")

    -- While escalate pane is still alive, reconcile_once merges control updates and spawns NOTHING
    local spawned_before_exit = #spawned
    H.stub(rexc, "block_exists", function(bid)
      return bid == esc_res.block_id
    end)
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.tasks.T1.budget_blocked_run, nil, "merge_control_updates must clear stale budget_blocked_run in daemon memory")
    assert_eq(#spawned, spawned_before_exit, "no review or triage spawned while escalate pane is open")

    -- Step 4: User edits worktree during escalation and exits the interactive pane
    assert_true(util.write_file(util.join_path(ctx.wt_dir, "src/app.lua"), "return 777 -- fixed interactively\n"))
    local esc_meta = ctx.st.tasks.T1.escalated_meta_path
    assert_true(type(esc_meta) == "string" and esc_meta ~= "", "escalated_meta_path present")
    assert_true(util.write_json(esc_meta, { status = "done", exit_code = 0 }, true))

    daemon.reconcile_once(ctx)

    -- Assert: ONLY ONE new review was spawned (total spawned increased by 1: review), ZERO old triage!
    assert_eq(#spawned, spawned_before_exit + 1, "exiting escalate must spawn exactly one new review and NOT old triage")
    assert_eq(ctx.st.tasks.T1.status, "reviewing", "task status is reviewing after escalate exit")
    assert_eq(ctx.st.tasks.T1.budget_blocked_run, nil, "budget_blocked_run remains nil")
    assert_true(find_active_by_phase(ctx.st, "review") ~= nil, "new review active run registered")
    assert_eq(find_active_by_phase(ctx.st, "triage"), nil, "stale triage MUST NOT be resurrected")

    -- Defense-in-depth check on 1d: even if a legacy/corrupted state somehow retains budget_blocked_run
    -- while a task already has an active run, 1d MUST NOT spawn a duplicate run!
    ctx.st.tasks.T1.budget_blocked_run = {
      task_id = "T1",
      role = "triage",
      phase = "triage",
      round = 1,
      cwd = ctx.wt_dir,
      prompt = "stale triage prompt",
    }
    ctx.st.tasks.T1.waiting_human = false
    assert_true(state.save(ctx.rdir, ctx.st))
    local count_before_1d = #spawned
    daemon.reconcile_once(ctx)
    assert_eq(#spawned, count_before_1d, "1d must never spawn blocked run when task already has an active run or non-waiting status")
    assert_eq(find_active_by_phase(ctx.st, "triage"), nil, "1d guard blocked stale triage dispatch")
  end)

  -- 19. Round 3 F3 regression: failing test case lines whose assertion detail includes summary-like
  --     text (`1 failed, 2 passed`) must NOT be misclassified as summary lines and discarded.
  test("failure_budget: failing test lines containing summary-like counts in assertion detail remain distinct", function()
    local eq_bar = string.rep("=", 18)
    local py_ab = table.concat({
      eq_bar .. " short test summary info " .. eq_bar,
      "FAILED tests/test_a.py::test_a - AssertionError: boom",
      "FAILED tests/test_b.py::test_b - AssertionError: 1 failed, 2 passed",
      eq_bar .. " 2 failed, 10 passed in 1.20s " .. eq_bar,
    }, "\n")
    local py_ac = table.concat({
      eq_bar .. " short test summary info " .. eq_bar,
      "FAILED tests/test_a.py::test_a - AssertionError: boom",
      "FAILED tests/test_c.py::test_c - AssertionError: 1 failed, 2 passed",
      eq_bar .. " 2 failed, 10 passed in 1.20s " .. eq_bar,
    }, "\n")
    local py_ab_more_pass = table.concat({
      eq_bar .. " short test summary info " .. eq_bar,
      "FAILED tests/test_a.py::test_a - AssertionError: boom",
      "FAILED tests/test_b.py::test_b - AssertionError: 1 failed, 2 passed",
      eq_bar .. " 2 failed, 25 passed in 2.45s " .. eq_bar,
    }, "\n")

    assert_true(
      util.error_signature(py_ab) ~= util.error_signature(py_ac),
      "swapping 2nd failing pytest case whose detail contains '1 failed, 2 passed' must change signature"
    )
    assert_eq(
      util.error_signature(py_ab),
      util.error_signature(py_ab_more_pass),
      "same two pytest failures with differing trailing summary pass count must still match"
    )

    -- Repo FAIL format whose detail contains summary-like text (`1 failed, 2 passed` / `; 2 passed`)
    local repo_ab = table.concat({
      "PASS  case_ok",
      "FAIL  case_a -> expected true",
      "FAIL  case_b -> expected summary 1 failed, 2 passed",
      "SUMMARY: 1 passed, 2 failed",
    }, "\n")
    local repo_ac = table.concat({
      "PASS  case_ok",
      "FAIL  case_a -> expected true",
      "FAIL  case_c -> expected summary 1 failed, 2 passed",
      "SUMMARY: 1 passed, 2 failed",
    }, "\n")
    local repo_ab_more_pass = table.concat({
      "PASS  case_ok",
      "PASS  case_ok_2",
      "FAIL  case_a -> expected true",
      "FAIL  case_b -> expected summary 1 failed, 2 passed",
      "SUMMARY: 2 passed, 2 failed",
    }, "\n")

    assert_true(
      util.error_signature(repo_ab) ~= util.error_signature(repo_ac),
      "swapping 2nd repo FAIL case whose detail contains '1 failed, 2 passed' must change signature"
    )
    assert_eq(
      util.error_signature(repo_ab),
      util.error_signature(repo_ab_more_pass),
      "same two repo FAIL cases with differing SUMMARY pass count must still match"
    )

    -- Plain assertion error containing summary-like counts must also remain distinguishable
    assert_true(
      util.error_signature("AssertionError: widget_alpha reported 1 failed, 2 passed")
        ~= util.error_signature("AssertionError: widget_beta reported 1 failed, 2 passed"),
      "plain AssertionError lines containing '1 failed, 2 passed' must not be dropped as summary lines"
    )
  end)

  -- 20. Round 3 F4 regression: host:port in plain errors must NOT be normalized like source file:line,
  --     while genuine source file:line(:col) stack frames with shifted lines still normalize to same signature.
  test("failure_budget: host:port errors remain distinct while shifted source-file stack frames still match", function()
    -- Different ports on internal/domain/URL hosts MUST produce different signatures
    assert_true(
      util.error_signature("RuntimeError: cannot connect to db.internal:5432")
        ~= util.error_signature("RuntimeError: cannot connect to db.internal:6379"),
      "different ports on db.internal must produce different signatures"
    )
    assert_true(
      util.error_signature("ConnectionError: dial tcp redis.local:6379: connection refused")
        ~= util.error_signature("ConnectionError: dial tcp redis.local:6380: connection refused"),
      "different ports on redis.local must produce different signatures"
    )
    assert_true(
      util.error_signature("HTTPError: upstream https://api.example.com:8443/v1 failed")
        ~= util.error_signature("HTTPError: upstream https://api.example.com:9443/v1 failed"),
      "different ports in URLs must produce different signatures"
    )
    assert_true(
      util.error_signature("RuntimeError: proxy http://service.py:8080 unreachable")
        ~= util.error_signature("RuntimeError: proxy http://service.py:9090 unreachable"),
      "URLs even with source-like TLD must keep port distinct"
    )

    -- Genuine source stack frames with shifted line/column numbers MUST produce identical signatures
    assert_eq(
      util.error_signature("lua: lua/util.lua:120: attempt to index a nil value"),
      util.error_signature("lua: lua/util.lua:145: attempt to index a nil value"),
      "Lua stack frame differing only by line number must match"
    )
    assert_eq(
      util.error_signature("TypeError: bad arg at handleRequest (src/server.ts:42:15)"),
      util.error_signature("TypeError: bad arg at handleRequest (src/server.ts:78:21)"),
      "TypeScript file:line:col stack frame differing only by line/col must match"
    )
    assert_eq(
      util.error_signature("    auth_test.go:42: expected 200, got 401"),
      util.error_signature("    auth_test.go:58: expected 200, got 401"),
      "Go test file:line differing only by line number must match"
    )
    assert_eq(
      util.error_signature("src/db.py:12: RuntimeError: cannot connect to db.internal:5432"),
      util.error_signature("src/db.py:37: RuntimeError: cannot connect to db.internal:5432"),
      "same host:port with shifted source file line number must match"
    )
    assert_true(
      util.error_signature("src/db.py:12: RuntimeError: cannot connect to db.internal:5432")
        ~= util.error_signature("src/db.py:37: RuntimeError: cannot connect to db.internal:6379"),
      "shifted source file line with DIFFERENT host:port must still differ"
    )
  end)

  -- 21. Round 3v2 F1 regression: pre-spawn budget check re-settles active time after slow preflight_quota
  --     so a parallel model crossing the limit during preflight blocks spawn_pane and keeps blocked phase.
  test("failure_budget: pre-spawn budget re-check blocks dispatch when parallel model crosses limit during preflight_quota", function()
    local tmp = H.tmpdir("wf-t4-f1-preflight")
    local ctx = make_worktree_fixture(tmp, "f1preflight", {
      max_run_seconds = 100,
      max_total_invocations = 40,
    })
    local spawned = stub_daemon_io()

    local fake_now = 99
    ctx.now = function() return fake_now end
    ctx.st.busy_seconds = 99
    ctx.st.total_invocations = 0
    ctx.st.tasks.T1.status = "working"
    ctx.st.tasks.T1.round = 1
    ctx.st.tasks.T1.accept_cmd = "true"
    util.mkdir_p(ctx.tdir)
    assert_true(util.atomic_write(util.join_path(ctx.tdir, "result-1.md"), "# Done\n"))
    assert_true(util.write_file(util.join_path(ctx.wt_dir, "src/app.lua"), "return 101\n"))

    -- Parallel T2 stays running throughout accept_cmd (0s) and slow preflight_quota (+5s: 99 -> 104 >= 100)
    local t2_meta = util.join_path(ctx.rdir, "tasks", "T2", "meta-code_simple-r1.json")
    ctx.st.active_runs = {
      ["T2:code:1:0"] = {
        run_key = "T2:code:1:0",
        task_id = "T2",
        role = "code_simple",
        phase = "code",
        round = 1,
        block_id = "blk-t2-pf",
        meta_path = t2_meta,
        started_epoch = 0,
      },
    }
    ctx._last_busy_epoch = 99
    assert_true(state.save(ctx.rdir, ctx.st))

    H.stub(rexc, "list_blocks", function()
      return { { block_id = "blk-t2-pf" } }
    end)

    H.stub(verify, "run_shell_check", function(_cwd, _cmd, log_path)
      util.mkdir_p(util.dirname(log_path))
      util.atomic_write(log_path, "ok\n")
      return { ok = true, exit_code = 0, timed_out = false, output = "ok\n", signature = "ok", log_path = log_path }
    end)

    local preflight_calls = 0
    H.stub(agent, "preflight_quota", function()
      preflight_calls = preflight_calls + 1
      fake_now = fake_now + 5 -- 99 -> 104 during slow AGY preflight
      return { ok = true }
    end)

    daemon.handle_code_done(ctx, { task_id = "T1", round = 1, role = "code_simple" })

    assert_eq(preflight_calls, 1, "preflight_quota ran before pre-spawn re-check")
    assert_eq(#spawned, 0, "spawn_pane must NOT be called once parallel model crossed 100s budget during preflight_quota")
    assert_eq(ctx.st.total_invocations, 0, "total_invocations must not increment when blocked before spawn_pane")
    assert_eq(ctx.st.busy_seconds, 104, "busy_seconds settled to 104s right before spawn_pane")
    assert_eq(ctx.st.waiting_human, true, "must enter budget waiting gate")
    assert_eq(ctx.st.waiting_kind, "budget", "waiting_kind must be budget")
    assert_true(ctx.st.tasks.T1.budget_blocked_run ~= nil and ctx.st.tasks.T1.budget_blocked_run.phase == "review", "blocked review phase preserved")
    assert_true(tostring(ctx.st.waiting_reason):find("104s/100s", 1, true) ~= nil, "reason reflects settled 104s/100s")

    -- Extending budget (+100s -> 200s) resumes review directly without re-coding
    local ext = run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "extend_budget" })
    assert_eq(ext.ok, true, "extend_budget succeeded")
    daemon.reconcile_once(ctx)
    assert_eq(#spawned, 1, "review spawned after extend_budget")
    assert_eq(ctx.st.tasks.T1.status, "reviewing", "resumed directly into reviewing")
    assert_eq(ctx.st.tasks.T1.round, 1, "did not re-code")
    assert_eq(ctx.st.busy_seconds, 109, "preflight +5s (104->109) settled cleanly without double-counting")
  end)

  -- 22. Round 3v2 F2 regression: extend_budget only unblocks waiting_kind == 'budget' tasks,
  --     leaving an error-gated task (even with preserved budget_blocked_run) waiting for explicit retry/abort.
  test("failure_budget: extend_budget only unblocks budget-gated tasks and preserves error-gated task with budget_blocked_run", function()
    local tmp = H.tmpdir("wf-t4-f2-err-vs-budget")
    local ctx = make_worktree_fixture(tmp, "f2errbud", {
      max_run_seconds = 1000,
      max_total_invocations = 1,
    })
    local spawned = stub_daemon_io()

    -- Add a second task T2 sharing the same run
    local wt2_dir = util.normalize_path(ctx.clone_dir) .. ".worktrees/2"
    local wt2, w2err = git.ensure_worktree(ctx.clone_dir, wt2_dir, ctx.st.branch .. "-T2", ctx.st.branch)
    assert_true(wt2 ~= nil, "ensure_worktree T2 failed: " .. tostring(w2err))
    ctx.st.task_order = { "T1", "T2" }
    ctx.st.tasks.T2 = {
      id = "T2",
      title = "Second task",
      description = "Parallel task",
      complexity = "simple",
      depends_on = {},
      owns = { "tests/test_app.lua" },
      test_points = { "second check" },
      accept_cmd = "true",
      status = "waiting",
      round = 1,
      worktree_slot = 2,
      worktree_dir = wt2.worktree_dir,
      task_branch = wt2.branch,
      base_sha = wt2.base_sha,
    }

    -- T1 previously failed spawn_pane while resuming review -> sits in error gate with preserved budget_blocked_run
    ctx.st.total_invocations = 1
    ctx.st.tasks.T1.status = "waiting"
    ctx.st.tasks.T1.budget_blocked_run = {
      task_id = "T1",
      role = "review",
      phase = "review",
      round = 1,
      attempt = 1,
      cwd = ctx.wt_dir,
      access = "read-only",
      prompt = "T1 review prompt",
    }
    state.set_waiting(ctx.st, "error", "failed to spawn Rex pane: transient ipc failure", { "retry", "abort" }, "T1")

    -- T2 subsequently hits budget gate on triage -> overwrites top-level waiting_kind to "budget"
    ctx.st.tasks.T2.budget_blocked_run = {
      task_id = "T2",
      role = "triage",
      phase = "triage",
      round = 1,
      attempt = 1,
      cwd = wt2.worktree_dir,
      access = "read-only",
      prompt = "T2 triage prompt",
    }
    state.set_waiting(ctx.st, "budget", "total invocation budget exceeded (1/1)", { "extend_budget", "abort" }, "T2")
    assert_true(state.save(ctx.rdir, ctx.st))

    -- Execute extend_budget: MUST resume ONLY T2 and MUST NOT clear T1's error gate!
    local ext = run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "extend_budget" })
    assert_eq(ext.ok, true, "extend_budget ok")
    assert_eq(#(ext.resumed or {}), 1, "only 1 task (T2) should be resumed by extend_budget")
    assert_eq(ext.resumed[1], "T2", "T2 resumed")

    local disk_after_ext = assert(state.load(ctx.rdir))
    assert_eq(disk_after_ext.tasks.T1.waiting_human, true, "T1 must remain waiting_human on disk")
    assert_eq(disk_after_ext.tasks.T1.waiting_kind, "error", "T1 must remain in error gate on disk")
    assert_true(disk_after_ext.tasks.T1.budget_blocked_run ~= nil and disk_after_ext.tasks.T1.budget_blocked_run.phase == "review", "T1 preserves its review recovery params")
    assert_eq(disk_after_ext.tasks.T2.waiting_human, false, "T2 waiting cleared on disk")
    assert_eq(disk_after_ext.waiting_human, true, "run top-level waiting remains true because T1 is still in error gate")
    assert_eq(disk_after_ext.waiting_kind, "error", "run top-level waiting_kind restored to error for T1")

    -- Reconcile in daemon memory (tests both merge_control_updates and 1d resume guard)
    daemon.reconcile_once(ctx)
    assert_eq(#spawned, 1, "only T2 triage spawned; T1 error-gated review must NOT auto-retry")
    assert_eq(ctx.st.tasks.T2.status, "triaging", "T2 resumed into triaging")
    assert_eq(ctx.st.tasks.T2.budget_blocked_run, nil, "T2 budget_blocked_run cleared once spawned")
    assert_eq(ctx.st.tasks.T1.status, "waiting", "T1 remains waiting")
    assert_eq(ctx.st.tasks.T1.waiting_human, true, "T1 remains waiting_human in daemon memory")
    assert_eq(ctx.st.tasks.T1.waiting_kind, "error", "T1 remains error-gated in daemon memory")
    assert_true(ctx.st.tasks.T1.budget_blocked_run ~= nil and ctx.st.tasks.T1.budget_blocked_run.phase == "review", "T1 review recovery params intact")
    assert_eq(ctx.st.waiting_human, true, "daemon memory top-level waiting_human stays true")
    assert_eq(ctx.st.waiting_kind, "error", "daemon memory top-level waiting_kind synced to error")

    -- Explicit retry on T1 (after extending budget again for 3rd invocation) now resumes T1's review cleanly
    run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "extend_budget" })
    local r1 = run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "retry", task_id = "T1" })
    assert_eq(r1.ok, true, "explicit retry on T1 ok")
    daemon.reconcile_once(ctx)
    assert_eq(#spawned, 2, "T1 review spawned after explicit retry")
    assert_eq(ctx.st.tasks.T1.status, "reviewing", "T1 resumed directly into reviewing")
    assert_eq(ctx.st.tasks.T1.round, 1, "T1 did not re-code")
    assert_eq(ctx.st.tasks.T1.budget_blocked_run, nil, "T1 budget_blocked_run cleared once spawned")
  end)

  -- 23. Round 3v2 F3 regression: unfreeze pending_rework_context persists until coding completes,
  --     so same-round quota auto-fallback keeps prior-round result & test log paths in task.md.
  test("failure_budget: unfreeze preserves prior result and test log paths across same-round quota auto-fallback", function()
    local tmp = H.tmpdir("wf-t4-f3-unfreeze-fb")
    local ctx = make_worktree_fixture(tmp, "f3unfreezefb", {
      auto_fallback_on_quota = true,
    })
    local spawned = stub_daemon_io()

    -- Ensure code_simple has a deterministic primary + fallback profile chain
    local primary_prof = ctx.cfg.roles.code_simple.profile
    local fallback_prof = nil
    for pname, _ in pairs(ctx.cfg.profiles or {}) do
      if pname ~= primary_prof then
        fallback_prof = pname
        break
      end
    end
    assert_true(fallback_prof ~= nil, "fixture config must contain at least 2 profiles")
    ctx.cfg.roles.code_simple.fallback = { fallback_prof }
    ctx.cfg.settings.auto_fallback_on_quota = true

    -- Round 1 fails accept_cmd with NEEDS_SPEC_CHANGE -> halts at spec_change gate
    util.mkdir_p(ctx.tdir)
    local res1_path = util.join_path(ctx.tdir, "result-1.md")
    local log1_path = util.join_path(ctx.tdir, "test-1.log")
    assert_true(util.atomic_write(res1_path, "# R1\nNEEDS_SPEC_CHANGE: need extra owns file\n"))
    ctx.st.tasks.T1.accept_cmd = "echo 'AssertionError: r1 failure' >&2; exit 1"
    assert_true(state.save(ctx.rdir, ctx.st))

    daemon.handle_code_done(ctx, { task_id = "T1", round = 1, role = "code_simple" })
    assert_eq(ctx.st.waiting_kind, "spec_change", "R1 halted at spec_change gate")

    -- Unfreeze requeues T1 with pending_rework_context referencing result-1.md and test-1.log
    local unf = run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "unfreeze" })
    assert_eq(unf.ok, true, "unfreeze ok")

    -- Initial round-2 dispatch succeeds
    daemon.reconcile_once(ctx)
    assert_eq(#spawned, 1, "initial round 2 coding pane spawned")
    assert_eq(ctx.st.tasks.T1.round, 2, "entered round 2")
    assert_true(
      type(ctx.st.tasks.T1.pending_rework_context) == "string" and ctx.st.tasks.T1.pending_rework_context ~= "",
      "pending_rework_context must NOT be cleared on initial spawn before coding completes"
    )

    local first_run = find_active_by_phase(ctx.st, "code")
    assert_true(first_run ~= nil, "active round 2 code run recorded")
    assert_eq(first_run.profile_name, primary_prof, "first attempt uses primary profile")

    -- First round-2 attempt fails with quota exhaustion -> triggers same-round auto-fallback!
    util.mkdir_p(util.dirname(first_run.log_path))
    assert_true(util.atomic_write(first_run.log_path, "Error: rate limit exceeded; quota exhausted\n"))
    daemon.handle_run_finished(ctx, first_run.run_key, { status = "error", exit_code = 1 })

    assert_eq(#spawned, 2, "same-round quota fallback spawned 2nd coding pane")
    assert_eq(ctx.st.tasks.T1.round, 2, "quota fallback stays in round 2")
    local fb_run = find_active_by_phase(ctx.st, "code")
    assert_true(fb_run ~= nil and fb_run.profile_name == fallback_prof, "switched to fallback profile")

    -- Regenerated task.md MUST retain both round-1 paths AND include the quota retry note!
    local brief_after_fb = util.read_file(util.join_path(ctx.tdir, "task.md")) or ""
    assert_true(brief_after_fb:find(res1_path, 1, true) ~= nil, "fallback task.md must still contain round 1 result path: " .. brief_after_fb)
    assert_true(brief_after_fb:find(log1_path, 1, true) ~= nil, "fallback task.md must still contain round 1 test log path: " .. brief_after_fb)
    assert_true(brief_after_fb:find("Retrying after quota exhaustion", 1, true) ~= nil, "fallback task.md merges quota retry note: " .. brief_after_fb)

    -- Once the fallback coding attempt completes cleanly (handle_code_done), pending_rework_context IS cleared
    ctx.st.tasks.T1.accept_cmd = "true"
    assert_true(util.write_file(util.join_path(ctx.wt_dir, "src/app.lua"), "return 202\n"))
    assert_true(util.atomic_write(util.join_path(ctx.tdir, "result-2.md"), "# R2 done\n"))
    ctx.st.active_runs = {}
    daemon.handle_code_done(ctx, { task_id = "T1", round = 2, role = "code_simple" })
    assert_eq(ctx.st.tasks.T1.pending_rework_context, nil, "pending_rework_context cleared once coding effectively finishes")
  end)

  -- 24. Round 3v2 F4 regression: summary-only outputs with 0 passed vs non-zero passed/skipped/total
  --     normalize to identical signatures and trigger 2nd-hit thrashing, while differing failure counts stay distinct.
  test("failure_budget: summary-only failures strip optional pass/skip/total segments so 0-vs-nonzero passed trips thrash", function()
    local eq_bar = string.rep("=", 14)
    local s_zero = util.error_signature("1 failed in 1.20s")
    local s_one = util.error_signature("1 failed, 1 passed in 1.30s")
    local s_many = util.error_signature("1 failed, 1572 passed, 3 skipped, 2 warnings, 1 deselected in 30.65s")
    local s_banner_zero = util.error_signature(eq_bar .. " 1 failed in 1.20s " .. eq_bar)
    local s_banner_one = util.error_signature(eq_bar .. " 1 failed, 1 passed in 1.30s " .. eq_bar)
    local s_two_fail = util.error_signature("2 failed in 1.20s")
    local s_fail_and_err = util.error_signature("1 failed, 1 error in 1.20s")

    assert_eq(s_zero, s_one, "'1 failed in 1.20s' and '1 failed, 1 passed in 1.30s' must have identical signature")
    assert_eq(s_zero, s_many, "adding passed/skipped/warnings/deselected clauses must not change summary-only signature")
    assert_eq(s_banner_zero, s_banner_one, "banner-wrapped 0-passed and 1-passed summaries must match")
    assert_true(s_zero ~= s_two_fail, "1 failed vs 2 failed must produce different signatures")
    assert_true(s_zero ~= s_fail_and_err, "1 failed vs 1 failed + 1 error must produce different signatures")

    -- Other runners' summary-only fallback lines
    assert_eq(
      util.error_signature("SUMMARY: 1 failed"),
      util.error_signature("SUMMARY: 0 passed, 1 failed"),
      "repo SUMMARY 0-passed vs no-passed clause must match"
    )
    assert_eq(
      util.error_signature("SUMMARY: 1 failed"),
      util.error_signature("SUMMARY: 15 passed, 1 failed, 2 skipped"),
      "repo SUMMARY with passed+skipped clauses must match"
    )
    assert_true(
      util.error_signature("SUMMARY: 1 failed") ~= util.error_signature("SUMMARY: 2 failed"),
      "repo SUMMARY with different failure counts must differ"
    )
    assert_eq(
      util.error_signature("Tests: 1 failed, 1 total"),
      util.error_signature("Tests: 1 failed, 10 passed, 11 total"),
      "Jest Tests summary 0-passed vs 10-passed must match"
    )
    assert_eq(
      util.error_signature("test result: FAILED. 0 passed; 1 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.05s"),
      util.error_signature("test result: FAILED. 12 passed; 1 failed; 3 ignored; 0 measured; 2 filtered out; finished in 0.42s"),
      "Cargo test result summary with differing passed/ignored/filtered counts must match"
    )

    -- 2nd-hit thrashing breaker must trip when going from 0 passed to 1 passed
    local task = { error_signatures = {} }
    local cfg_thr = { settings = { thrash_repeat_limit = 2 } }
    local hit1, _ = verify.record_failure_and_check_thrash(task, s_zero, cfg_thr)
    local hit2, rep2 = verify.record_failure_and_check_thrash(task, s_one, cfg_thr)
    assert_eq(hit1, false, "1st summary-only failure does not trip thrashing")
    assert_eq(hit2, true, "2nd failure ('1 failed, 1 passed') must trip thrashing immediately")
    assert_eq(rep2, 2, "repeat count is 2")
  end)

  -- 25. Round 3v2 F5 regression: lockfile setup_cmd own duration is excluded from busy_seconds,
  --     while overlapping parallel active model runtime during setup_cmd is still counted accurately.
  test("failure_budget: lockfile setup_cmd own time is excluded from busy_seconds while overlapping parallel models are counted", function()
    -- Part A: setup_cmd alone (no parallel model) takes 60s -> adds 0s; merge test takes 10s -> adds 10s
    local tmp1 = H.tmpdir("wf-t4-f5-setup-only")
    local ctx1 = make_worktree_fixture(tmp1, "f5setuponly")
    stub_daemon_io()

    assert_true(util.write_file(util.join_path(ctx1.wt_dir, "src/app.lua"), "return 501\n"))
    local cand1 = assert(git.candidate_tree(ctx1.wt_dir, ctx1.st.tasks.T1.base_sha, nil, { tree_only = true }))
    ctx1.st.tasks.T1.reviewed_tree = cand1.tree
    ctx1.st.tasks.T1.lockfiles_changed = { "package-lock.json" }
    ctx1.st.tasks.T1.needs_merge_test = true
    ctx1.st.busy_seconds = 50
    local now1 = 100
    ctx1.now = function() return now1 end
    assert_true(state.save(ctx1.rdir, ctx1.st))

    H.stub(config, "load_project_config", function()
      return { setup_cmd = "install-deps-fake", test_cmd = "merge-test-fake" }
    end)
    local cmds_seen1 = {}
    H.stub(verify, "run_shell_check", function(_cwd, cmd, log_path)
      cmds_seen1[#cmds_seen1 + 1] = cmd
      if cmd == "install-deps-fake" then
        now1 = now1 + 60 -- 100 -> 160 (setup_cmd own duration must NOT be billed)
      elseif cmd == "merge-test-fake" then
        now1 = now1 + 10 -- 160 -> 170 (actual test duration MUST be billed)
      end
      util.mkdir_p(util.dirname(log_path))
      util.atomic_write(log_path, "ok\n")
      return { ok = true, exit_code = 0, timed_out = false, output = "ok\n", signature = "ok", log_path = log_path }
    end)

    daemon.finish_and_merge_task(ctx1, "T1")
    assert_eq(ctx1.st.tasks.T1.status, "done", "T1 merged cleanly after lockfile setup + merge test")
    assert_eq(cmds_seen1[1], "install-deps-fake", "setup_cmd executed first")
    assert_eq(cmds_seen1[2], "merge-test-fake", "merge test_cmd executed second")
    assert_eq(ctx1.st.busy_seconds, 60, "busy_seconds = 50 + 0 (setup) + 10 (test) = 60, NOT 120")

    -- Part B: setup_cmd [100,160] overlaps with parallel T2 active on [80,125], then merge test runs [160,175]
    local tmp2 = H.tmpdir("wf-t4-f5-setup-overlap")
    local ctx2 = make_worktree_fixture(tmp2, "f5setupoverlap")
    stub_daemon_io()

    assert_true(util.write_file(util.join_path(ctx2.wt_dir, "src/app.lua"), "return 502\n"))
    local cand2 = assert(git.candidate_tree(ctx2.wt_dir, ctx2.st.tasks.T1.base_sha, nil, { tree_only = true }))
    ctx2.st.tasks.T1.reviewed_tree = cand2.tree
    ctx2.st.tasks.T1.lockfiles_changed = { "Cargo.lock" }
    ctx2.st.tasks.T1.needs_merge_test = true
    ctx2.st.busy_seconds = 20
    local now2 = 100
    ctx2.now = function() return now2 end

    local t2_meta = util.join_path(ctx2.rdir, "tasks", "T2", "meta-code_simple-r1.json")
    ctx2.st.active_runs = {
      ["T2:code:1:80"] = {
        run_key = "T2:code:1:80",
        task_id = "T2",
        role = "code_simple",
        phase = "code",
        round = 1,
        block_id = "blk-t2-setup",
        meta_path = t2_meta,
        started_epoch = 80,
      },
    }
    ctx2._last_busy_epoch = 100
    assert_true(state.save(ctx2.rdir, ctx2.st))

    H.stub(rexc, "list_blocks", function()
      return { { block_id = "blk-t2-setup" } }
    end)

    H.stub(verify, "run_shell_check", function(_cwd, cmd, log_path)
      if cmd == "install-deps-fake" then
        -- T2 finishes partway through setup_cmd at t=125; setup_cmd itself finishes at t=160
        util.mkdir_p(util.dirname(t2_meta))
        assert_true(util.write_json(t2_meta, {
          status = "done",
          role = "code_simple",
          task_id = "T2",
          exit_code = 0,
          started_at = 80,
          ended_at = 125,
          duration_seconds = 45,
        }, true))
        now2 = now2 + 60 -- 100 -> 160
      elseif cmd == "merge-test-fake" then
        now2 = now2 + 15 -- 160 -> 175
      end
      util.mkdir_p(util.dirname(log_path))
      util.atomic_write(log_path, "ok\n")
      return { ok = true, exit_code = 0, timed_out = false, output = "ok\n", signature = "ok", log_path = log_path }
    end)

    daemon.finish_and_merge_task(ctx2, "T1")
    assert_eq(ctx2.st.tasks.T1.status, "done", "T1 merged cleanly with overlapping parallel T2")
    -- Expected: 20 (initial) + 25 (parallel T2 active [100,125]) + 0 (setup-only [125,160]) + 15 (test [160,175]) = 60
    assert_eq(ctx2.st.busy_seconds, 60, "overlapping parallel T2 [100,125]=25s + test [160,175]=15s counted; setup-only [125,160]=35s excluded")

    -- Follow-up tick at t=180 (with T2 still in active_runs and its meta.ended_at=125 already settled):
    -- reconcile_once must NOT double-count T2 or add idle [175,180]
    ctx2.st.task_order = { "T1", "T2" }
    ctx2.st.tasks.T2 = {
      id = "T2",
      title = "Parallel T2",
      description = "Sibling task",
      complexity = "simple",
      depends_on = {},
      owns = { "tests/test_app.lua" },
      test_points = { "sibling check" },
      accept_cmd = "true",
      status = "working",
      round = 1,
      worktree_slot = 2,
      worktree_dir = ctx2.wt_dir,
      task_branch = ctx2.st.tasks.T1.task_branch,
      base_sha = ctx2.st.tasks.T1.base_sha,
    }
    util.mkdir_p(state.task_dir(ctx2.rdir, "T2"))
    assert_true(util.atomic_write(util.join_path(state.task_dir(ctx2.rdir, "T2"), "result-1.md"), "# T2\n"))
    assert_true(state.save(ctx2.rdir, ctx2.st))
    now2 = 180
    daemon.reconcile_once(ctx2)
    assert_eq(ctx2.st.busy_seconds, 60, "busy_seconds remains 60 with zero double-counting after T2 finishes")
  end)

  -- 26. Round 3v3 F1 regression: mid-run plan update via CR during budget pause invalidates
  --     reviewed_tree and pending review/triage budget_blocked_run when accept_cmd/test_points/description/owns change,
  --     forcing re-verification under the updated contract while preserving worktree & round.
  test("failure_budget: CR plan change during budget pause invalidates stale review/triage and re-verifies updated accept_cmd", function()
    local tmp = H.tmpdir("wf-t4-r3v3-f1")
    local ctx = make_worktree_fixture(tmp, "r3v3f1", {
      max_total_invocations = 1,
      max_run_seconds = 3600,
    })
    local spawned = stub_daemon_io()

    assert_true(util.write_file(util.join_path(ctx.wt_dir, "src/app.lua"), "return 99\n"))
    util.mkdir_p(ctx.tdir)
    assert_true(util.atomic_write(util.join_path(ctx.tdir, "result-1.md"), "# Round 1 done\n"))
    ctx.st.total_invocations = 1 -- hits budget limit right before review
    assert_true(state.save(ctx.rdir, ctx.st))

    -- Step 1: accept_cmd ("true") passes, then review hits budget gate
    daemon.handle_code_done(ctx, { task_id = "T1", round = 1, role = "code_simple" })
    assert_eq(#spawned, 0, "review blocked by budget")
    assert_eq(ctx.st.waiting_kind, "budget", "entered budget gate")
    assert_true(ctx.st.tasks.T1.reviewed_tree ~= nil and ctx.st.tasks.T1.reviewed_tree ~= "", "reviewed_tree recorded before budget block")
    assert_true(ctx.st.tasks.T1.budget_blocked_run ~= nil and ctx.st.tasks.T1.budget_blocked_run.phase == "review", "blocked review saved")

    -- Step 2: CR freezes run and updates 02-plan.json with a NEW failing accept_cmd + updated test_points
    local cr = run_main_cmd(ctx.iso_repo, { cmd = "cr", run_dir = ctx.rdir, reason = "tighten acceptance check", impacted = "T1" })
    assert_eq(cr.ok, true, "cr succeeded")

    local updated_plan = {
      tasks = {
        {
          id = "T1",
          title = "Implement feature",
          description = "Demo task description",
          complexity = "simple",
          depends_on = {},
          owns = { "src/app.lua" },
          test_points = { "handles bounds", "rejects invalid input" },
          accept_cmd = "false",
        },
      },
    }
    assert_true(util.write_json(util.join_path(ctx.rdir, "02-plan.json"), updated_plan, true))

    -- Step 3: unfreeze syncs updated plan; stale reviewed_tree and budget_blocked_run must be invalidated
    local unf = run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "unfreeze" })
    assert_eq(unf.ok, true, "unfreeze ok")

    local after_unf = assert(state.load(ctx.rdir))
    assert_eq(after_unf.tasks.T1.accept_cmd, "false", "new accept_cmd synced")
    assert_eq(after_unf.tasks.T1.reviewed_tree, nil, "stale reviewed_tree cleared after accept_cmd change")
    assert_eq(after_unf.tasks.T1.budget_blocked_run, nil, "stale review budget_blocked_run cleared")
    assert_eq(after_unf.tasks.T1.needs_reverify, true, "needs_reverify marked for preserved worktree")
    assert_eq(after_unf.tasks.T1.round, 1, "coding round preserved as 1")
    assert_eq(after_unf.tasks.T1.worktree_dir, ctx.wt_dir, "worktree preserved")
    assert_eq(after_unf.tasks.T1.waiting_human, true, "T1 still paused at budget gate until extend_budget")
    assert_eq(after_unf.tasks.T1.waiting_kind, "budget", "waiting_kind stays budget")

    -- Step 4: extend_budget -> daemon re-runs NEW accept_cmd ("false"), MUST NOT enter review or merge!
    local ext = run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "extend_budget" })
    assert_eq(ext.ok, true, "extend_budget ok")

    local ran_cmds = {}
    local real_check = verify.run_shell_check
    local restore_chk = H.stub(verify, "run_shell_check", function(cwd, cmd, log_path, timeout_sec)
      ran_cmds[#ran_cmds + 1] = cmd
      return real_check(cwd, cmd, log_path, timeout_sec)
    end)
    daemon.reconcile_once(ctx)
    restore_chk()

    assert_eq(#ran_cmds, 1, "new accept_cmd must be re-executed after extend_budget")
    assert_eq(ran_cmds[1], "false", "re-verification ran the updated accept_cmd")
    assert_true(find_active_by_phase(ctx.st, "review") == nil, "failing new accept_cmd must NOT enter review")
    assert_true(ctx.st.tasks.T1.status ~= "done", "failing new accept_cmd must NEVER merge")
    assert_eq(ctx.st.tasks.T1.round, 2, "failed re-verification transitions to rework coding round 2")
    assert_true(find_active_by_phase(ctx.st, "code") ~= nil, "rework coding run dispatched after new accept_cmd failed")

    -- Part B: Passing new accept_cmd + changed test_points on triage-blocked task re-verifies at SAME round
    --         without re-coding and spawns a fresh review prompt referencing the updated test_points.
    local tmp2 = H.tmpdir("wf-t4-r3v3-f1-pass")
    local ctx2 = make_worktree_fixture(tmp2, "r3v3f1pass", {
      max_total_invocations = 1,
      max_run_seconds = 3600,
    })
    local spawned2 = stub_daemon_io()
    assert_true(util.write_file(util.join_path(ctx2.wt_dir, "src/app.lua"), "return 100\n"))
    util.mkdir_p(ctx2.tdir)
    assert_true(util.atomic_write(util.join_path(ctx2.tdir, "result-1.md"), "# Round 1 done\n"))
    local cand2 = assert(git.candidate_tree(ctx2.wt_dir, ctx2.st.tasks.T1.base_sha, nil, { tree_only = true }))
    ctx2.st.total_invocations = 1
    ctx2.st.tasks.T1.reviewed_tree = cand2.tree
    ctx2.st.tasks.T1.status = "waiting"
    ctx2.st.tasks.T1.budget_blocked_run = {
      task_id = "T1",
      role = "triage",
      phase = "triage",
      round = 1,
      attempt = 1,
      cwd = ctx2.wt_dir,
      access = "read-only",
      prompt = "OLD STALE TRIAGE PROMPT",
    }
    state.set_waiting(ctx2.st, "budget", "total invocation budget exceeded (1/1)", { "extend_budget", "abort" }, "T1")
    assert_true(state.save(ctx2.rdir, ctx2.st))

    local plan2 = {
      tasks = {
        {
          id = "T1",
          title = "Implement feature",
          description = "Updated description for v2",
          complexity = "simple",
          depends_on = {},
          owns = { "src/app.lua" },
          test_points = { "NEW_TEST_POINT_ALPHA" },
          accept_cmd = "echo NEW_ACCEPT_OK",
        },
      },
    }
    assert_true(util.write_json(util.join_path(ctx2.rdir, "02-plan.json"), plan2, true))
    run_main_cmd(ctx2.iso_repo, { cmd = "resolve", run_dir = ctx2.rdir, action = "unfreeze" })
    run_main_cmd(ctx2.iso_repo, { cmd = "resolve", run_dir = ctx2.rdir, action = "extend_budget" })

    daemon.reconcile_once(ctx2)
    assert_eq(ctx2.st.tasks.T1.round, 1, "re-verification with passing new accept_cmd keeps round=1 (no re-coding)")
    assert_eq(ctx2.st.tasks.T1.status, "reviewing", "task entered fresh review instead of stale triage")
    assert_eq(#spawned2, 1, "spawned fresh review pane")
    local rev_run = find_active_by_phase(ctx2.st, "review")
    assert_true(rev_run ~= nil, "active run is fresh review, not stale triage")
    assert_true(
      tostring(rev_run.prompt):find("OLD STALE TRIAGE PROMPT", 1, true) == nil,
      "fresh review prompt must not reuse stale triage prompt"
    )
    local test1_log = util.read_file(util.join_path(ctx2.tdir, "test-1.log")) or ""
    assert_true(test1_log:find("NEW_ACCEPT_OK", 1, true) ~= nil, "fresh test-1.log captured output from updated accept_cmd")
  end)

  -- 27. Round 3v3 F2 regression: unfreeze preserves worktree slot for pending tasks holding a worktree
  --     so a newly added prerequisite dependency task uses a separate slot and never clobbers the original worktree.
  test("failure_budget: unfreeze reserves worktree slot for pending resume task when new prerequisite task is added", function()
    -- Case A: Original task T1 has uncommitted dirty modifications in slot 1
    local tmp = H.tmpdir("wf-t4-r3v3-f2-dirty")
    local ctx = make_worktree_fixture(tmp, "r3v3f2dirty")
    local spawned = stub_daemon_io()

    local dirty_file = util.join_path(ctx.wt_dir, "src/app.lua")
    local dirty_content = "return 't1-uncommitted-work'\n"
    assert_true(util.write_file(dirty_file, dirty_content))
    util.mkdir_p(ctx.tdir)
    assert_true(util.atomic_write(
      util.join_path(ctx.tdir, "result-1.md"),
      "# Round 1\nNEEDS_SPEC_CHANGE: add prerequisite task T2 before T1\n"
    ))
    ctx.st.tasks.T1.accept_cmd = "false"
    assert_true(state.save(ctx.rdir, ctx.st))

    -- T1 hits spec_change gate with worktree_slot=1 preserved
    daemon.handle_code_done(ctx, { task_id = "T1", round = 1, role = "code_simple" })
    assert_eq(ctx.st.waiting_kind, "spec_change", "T1 halted at spec_change gate")
    assert_eq(ctx.st.tasks.T1.worktree_slot, 1, "T1 owns slot 1")

    -- CR adds prerequisite T2 before T1
    local updated_plan = {
      tasks = {
        {
          id = "T2",
          title = "Add prerequisite helper",
          description = "Create helper module",
          complexity = "simple",
          depends_on = {},
          owns = { "src/helper.lua" },
          test_points = { "helper works" },
          accept_cmd = "true",
        },
        {
          id = "T1",
          title = "Implement feature",
          description = "Demo task description",
          complexity = "simple",
          depends_on = { "T2" },
          owns = { "src/app.lua" },
          test_points = { "handles bounds" },
          accept_cmd = "true",
        },
      },
    }
    assert_true(util.write_json(util.join_path(ctx.rdir, "02-plan.json"), updated_plan, true))

    local unf = run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "unfreeze" })
    assert_eq(unf.ok, true, "unfreeze succeeded")

    -- Reconcile dispatches T2 (T1 is pending, waiting on T2)
    daemon.reconcile_once(ctx)
    assert_eq(#spawned, 1, "T2 dispatched")
    assert_eq(ctx.st.tasks.T2.status, "working", "T2 is working")
    assert_eq(ctx.st.tasks.T1.status, "pending", "T1 remains pending until T2 finishes")
    assert_eq(ctx.st.tasks.T2.worktree_slot, 2, "T2 must allocate slot 2, NOT steal T1's slot 1")
    assert_true(ctx.st.tasks.T2.worktree_dir ~= ctx.st.tasks.T1.worktree_dir, "T2 uses a distinct worktree directory")
    assert_eq(util.read_file(dirty_file), dirty_content, "T1's uncommitted changes in slot 1 remain intact")

    local br_t1 = rex.exec({ "git", "-C", ctx.st.tasks.T1.worktree_dir, "rev-parse", "--abbrev-ref", "HEAD" })
    assert_true(br_t1 and br_t1.ok, "git rev-parse in T1 worktree ok")
    assert_eq(util.trim(br_t1.stdout), ctx.st.tasks.T1.task_branch, "T1 slot 1 stayed on T1 branch")

    local br_t2 = rex.exec({ "git", "-C", ctx.st.tasks.T2.worktree_dir, "rev-parse", "--abbrev-ref", "HEAD" })
    assert_true(br_t2 and br_t2.ok, "git rev-parse in T2 worktree ok")
    assert_eq(util.trim(br_t2.stdout), ctx.st.tasks.T2.task_branch, "T2 slot 2 is on T2 branch")

    -- Case B: Original task T1 has a CLEAN worktree (committed work on T1 branch) in slot 1;
    --         without slot reservation, git.ensure_worktree would silently switch slot 1 to T2's branch!
    local tmp2 = H.tmpdir("wf-t4-r3v3-f2-clean")
    local ctx2 = make_worktree_fixture(tmp2, "r3v3f2clean")
    local spawned2 = stub_daemon_io()

    assert_true(util.write_file(util.join_path(ctx2.wt_dir, "src/app.lua"), "return 't1-committed-work'\n"))
    local c_ok = git.commit_all(ctx2.wt_dir, "T1 wip commit")
    assert_true(c_ok ~= nil, "committed T1 work in slot 1 so tree is clean")
    local t1_sha_before = util.trim((rex.exec({ "git", "-C", ctx2.wt_dir, "rev-parse", "HEAD" }) or {}).stdout or "")

    util.mkdir_p(ctx2.tdir)
    assert_true(util.atomic_write(
      util.join_path(ctx2.tdir, "result-1.md"),
      "# Round 1\nNEEDS_SPEC_CHANGE: add prerequisite T2 first\n"
    ))
    ctx2.st.tasks.T1.accept_cmd = "false"
    assert_true(state.save(ctx2.rdir, ctx2.st))

    daemon.handle_code_done(ctx2, { task_id = "T1", round = 1, role = "code_simple" })
    assert_eq(ctx2.st.waiting_kind, "spec_change", "T1 halted at spec_change gate (clean tree)")

    assert_true(util.write_json(util.join_path(ctx2.rdir, "02-plan.json"), updated_plan, true))
    run_main_cmd(ctx2.iso_repo, { cmd = "resolve", run_dir = ctx2.rdir, action = "unfreeze" })
    daemon.reconcile_once(ctx2)

    assert_eq(#spawned2, 1, "T2 dispatched cleanly")
    assert_eq(ctx2.st.tasks.T2.worktree_slot, 2, "T2 allocated slot 2 even when T1 slot 1 is clean")
    local br_t1_after = util.trim((rex.exec({ "git", "-C", ctx2.wt_dir, "rev-parse", "--abbrev-ref", "HEAD" }) or {}).stdout or "")
    local sha_t1_after = util.trim((rex.exec({ "git", "-C", ctx2.wt_dir, "rev-parse", "HEAD" }) or {}).stdout or "")
    assert_eq(br_t1_after, ctx2.st.tasks.T1.task_branch, "clean slot 1 branch was NOT overwritten by T2")
    assert_eq(sha_t1_after, t1_sha_before, "clean slot 1 commit SHA was NOT overwritten by T2")
  end)

  -- 28. Round 3v3 F3 regression: OSC `blocked` human-wait intervals on active_runs are excluded
  --     from busy_seconds (both single blocked run and parallel blocked + active run/test).
  test("failure_budget: OSC blocked wait intervals on active_runs are excluded from busy_seconds in single and parallel runs", function()
    -- Part A: Single model enters OSC blocked for hours -> busy_seconds must NOT grow or exhaust budget
    local tmp1 = H.tmpdir("wf-t4-r3v3-f3-single")
    local ctx1 = make_worktree_fixture(tmp1, "r3v3f3single", {
      max_run_seconds = 100,
      max_total_invocations = 40,
    })
    stub_daemon_io()

    local now1 = 1000
    ctx1.now = function() return now1 end
    local t1_meta = util.join_path(ctx1.tdir, "meta-code_simple-r1.json")
    ctx1.st.busy_seconds = 0
    ctx1.st.active_runs = {
      ["T1:code_simple:1:1000"] = {
        run_key = "T1:code_simple:1:1000",
        task_id = "T1",
        role = "code_simple",
        phase = "code",
        round = 1,
        block_id = "blk-t1-single",
        meta_path = t1_meta,
        log_path = util.join_path(ctx1.tdir, "logs", "code_simple-r1.log"),
        cwd = ctx1.wt_dir,
        started_epoch = 1000,
      },
    }
    ctx1._last_busy_epoch = 1000
    assert_true(state.save(ctx1.rdir, ctx1.st))

    H.stub(rexc, "list_blocks", function()
      return { { block_id = "blk-t1-single" } }
    end)

    -- Active for 20s [1000, 1020], then terminal reports OSC blocked waiting for human input
    now1 = 1020
    local should_tick = daemon.handle_program_status_changed(ctx1, {
      block_id = "blk-t1-single",
      record = { state = "blocked", msg = "waiting for user confirmation" },
    })
    assert_eq(should_tick, true, "OSC blocked triggers tick")
    assert_eq(ctx1.st.waiting_kind, "blocked", "waiting_kind set to blocked")
    daemon.reconcile_once(ctx1)
    assert_eq(ctx1.st.busy_seconds, 20, "only active [1000,1020]=20s counted before block")

    -- 2 hours pass while still blocked in active_runs -> 0s added, budget remains OK
    now1 = 8220
    daemon.reconcile_once(ctx1)
    assert_eq(ctx1.st.busy_seconds, 20, "2 hours of OSC blocked human wait must add 0s to busy_seconds")
    assert_eq(daemon.budget_ok(ctx1.cfg, ctx1.st), true, "budget must NOT be exhausted during blocked wait")

    -- User answers prompt at t=10000 -> OSC working exits blocked wait
    now1 = 10000
    local unblock_tick = daemon.handle_program_status_changed(ctx1, {
      block_id = "blk-t1-single",
      record = { state = "working" },
    })
    assert_eq(unblock_tick, true, "exiting blocked state triggers tick")
    assert_eq(ctx1.st.waiting_human, false, "blocked waiting gate cleared when terminal resumes working")
    daemon.reconcile_once(ctx1)
    assert_eq(ctx1.st.busy_seconds, 20, "entire blocked interval [1020,10000] excluded from busy_seconds")

    -- T1 works for 30s more [10000, 10030] and finishes; tick arrives late at t=10045
    util.mkdir_p(ctx1.tdir)
    assert_true(util.atomic_write(util.join_path(ctx1.tdir, "result-1.md"), "# Done\n"))
    assert_true(util.write_json(t1_meta, {
      status = "done",
      role = "code_simple",
      task_id = "T1",
      exit_code = 0,
      started_at = 1000,
      ended_at = 10030,
      duration_seconds = 9030,
    }, true))
    H.stub(verify, "run_shell_check", function(_cwd, _cmd, log_path)
      util.mkdir_p(util.dirname(log_path))
      util.atomic_write(log_path, "ok\n")
      return { ok = true, exit_code = 0, timed_out = false, output = "ok\n", signature = "ok", log_path = log_path }
    end)

    now1 = 10045
    daemon.reconcile_once(ctx1)
    assert_eq(ctx1.st.busy_seconds, 50, "exact active time = 20s pre-block + 30s post-unblock = 50s")
    assert_eq(daemon.budget_ok(ctx1.cfg, ctx1.st), true, "budget still OK after 50s active work")

    -- Part B: Parallel run where T1 is OSC blocked while T2 model and T2 sync test keep running
    local tmp2 = H.tmpdir("wf-t4-r3v3-f3-parallel")
    local ctx2 = make_worktree_fixture(tmp2, "r3v3f3parallel", {
      max_run_seconds = 500,
      max_total_invocations = 40,
    })
    stub_daemon_io()

    ctx2.st.task_order = { "T1", "T2" }
    ctx2.st.tasks.T2 = {
      id = "T2",
      title = "Parallel sibling",
      description = "Sibling task",
      complexity = "simple",
      depends_on = {},
      owns = { "tests/test_app.lua" },
      test_points = { "sibling works" },
      accept_cmd = "true",
      status = "working",
      round = 1,
      worktree_slot = 2,
      worktree_dir = ctx2.wt_dir,
      task_branch = ctx2.st.tasks.T1.task_branch,
      base_sha = ctx2.st.tasks.T1.base_sha,
    }
    local t1_meta2 = util.join_path(ctx2.tdir, "meta-code_simple-r1.json")
    local t2_dir = state.task_dir(ctx2.rdir, "T2")
    local t2_meta2 = util.join_path(t2_dir, "meta-code_simple-r1.json")
    util.mkdir_p(t2_dir)
    assert_true(util.atomic_write(util.join_path(t2_dir, "result-1.md"), "# T2 Done\n"))

    local now2 = 2000
    ctx2.now = function() return now2 end
    ctx2.st.busy_seconds = 0
    ctx2.st.active_runs = {
      ["T1:code_simple:1:2000"] = {
        run_key = "T1:code_simple:1:2000",
        task_id = "T1",
        role = "code_simple",
        phase = "code",
        round = 1,
        block_id = "blk-t1-par",
        meta_path = t1_meta2,
        log_path = util.join_path(ctx2.tdir, "logs", "code_simple-r1.log"),
        cwd = ctx2.wt_dir,
        started_epoch = 2000,
      },
      ["T2:code_simple:1:2000"] = {
        run_key = "T2:code_simple:1:2000",
        task_id = "T2",
        role = "code_simple",
        phase = "code",
        round = 1,
        block_id = "blk-t2-par",
        meta_path = t2_meta2,
        log_path = util.join_path(t2_dir, "logs", "code_simple-r1.log"),
        cwd = ctx2.wt_dir,
        started_epoch = 2000,
      },
    }
    ctx2._last_busy_epoch = 2000
    assert_true(state.save(ctx2.rdir, ctx2.st))

    H.stub(rexc, "list_blocks", function()
      return { { block_id = "blk-t1-par" }, { block_id = "blk-t2-par" } }
    end)

    -- At t=2015, T1 enters OSC blocked while T2 continues running
    now2 = 2015
    daemon.handle_program_status_changed(ctx2, {
      block_id = "blk-t1-par",
      record = { state = "blocked", msg = "T1 waiting for input" },
    })

    -- T2 finishes at ended_at=2050; tick runs at t=2060 and T2 accept_cmd takes 12s [2060,2072]
    assert_true(util.write_json(t2_meta2, {
      status = "done",
      role = "code_simple",
      task_id = "T2",
      exit_code = 0,
      started_at = 2000,
      ended_at = 2050,
      duration_seconds = 50,
    }, true))
    H.stub(verify, "run_shell_check", function(_cwd, _cmd, log_path)
      now2 = now2 + 12 -- 2060 -> 2072
      util.mkdir_p(util.dirname(log_path))
      util.atomic_write(log_path, "ok\n")
      return { ok = true, exit_code = 0, timed_out = false, output = "ok\n", signature = "ok", log_path = log_path }
    end)

    now2 = 2060
    daemon.reconcile_once(ctx2)
    -- Expected so far:
    --   [2000,2015] T1+T2 union -> covered by T2 [2000,2050] = 50s
    --   [2050,2060] T1 blocked, T2 already ended = 0s
    --   [2060,2072] T2 sync accept_cmd = 12s
    --   Total = 62s
    assert_eq(ctx2.st.busy_seconds, 62, "parallel T2 [2000,2050]=50s + T2 test [2060,2072]=12s counted; T1 blocked gap [2050,2060] excluded")

    -- Mark T2 done and remove its review run so only blocked T1 remains in active_runs; advance 400s -> 0s added
    ctx2.st.tasks.T2.status = "done"
    for k, rec in pairs(ctx2.st.active_runs or {}) do
      if rec.task_id == "T2" then ctx2.st.active_runs[k] = nil end
    end
    now2 = 2472
    daemon.reconcile_once(ctx2)
    assert_eq(ctx2.st.busy_seconds, 62, "400s with only blocked T1 in active_runs adds 0s")

    -- T1 exits blocked at t=2500 and finishes at ended_at=2525 -> adds [2500,2525]=25s -> total 87s
    now2 = 2500
    daemon.handle_program_status_changed(ctx2, {
      block_id = "blk-t1-par",
      record = { state = "working" },
    })
    util.mkdir_p(ctx2.tdir)
    assert_true(util.atomic_write(util.join_path(ctx2.tdir, "result-1.md"), "# T1 Done\n"))
    assert_true(util.write_json(t1_meta2, {
      status = "done",
      role = "code_simple",
      task_id = "T1",
      exit_code = 0,
      started_at = 2000,
      ended_at = 2525,
      duration_seconds = 525,
    }, true))
    H.stub(verify, "run_shell_check", function(_cwd, _cmd, log_path)
      util.mkdir_p(util.dirname(log_path))
      util.atomic_write(log_path, "ok\n")
      return { ok = true, exit_code = 0, timed_out = false, output = "ok\n", signature = "ok", log_path = log_path }
    end)

    now2 = 2530
    daemon.reconcile_once(ctx2)
    assert_eq(ctx2.st.busy_seconds, 87, "after T1 resumes and runs [2500,2525]=25s, total busy_seconds = 62 + 25 = 87s")
  end)

  -- 29. Round 3v3 F4 regression: Go test failures associate `--- FAIL: TestX` with their package path
  --     so identically named failing tests across different packages never collide into the same signature.
  test("failure_budget: Go same-named test failures in different packages produce distinct signatures while same package normalizes timing", function()
    local go_pkg_a_1 = table.concat({
      "=== RUN   TestAuth",
      "    auth_test.go:42: expected 200, got 401",
      "--- FAIL: TestAuth (0.01s)",
      "FAIL",
      "FAIL\texample.com/app/pkg/auth\t0.015s",
      "FAIL",
    }, "\n")
    local go_pkg_b_1 = table.concat({
      "=== RUN   TestAuth",
      "    admin_test.go:19: expected 200, got 403",
      "--- FAIL: TestAuth (0.01s)",
      "FAIL",
      "FAIL\texample.com/app/pkg/admin\t0.015s",
      "FAIL",
    }, "\n")
    local go_pkg_a_2 = table.concat({
      "ok  \texample.com/app/pkg/util\t0.004s",
      "=== RUN   TestAuth",
      "    auth_test.go:49: expected 200, got 401",
      "--- FAIL: TestAuth (0.12s)",
      "FAIL",
      "FAIL\texample.com/app/pkg/auth\t0.145s\tcoverage: 61.2% of statements",
      "ok  \texample.com/app/pkg/other\t0.009s",
      "FAIL",
    }, "\n")

    local sig_a1 = util.error_signature(go_pkg_a_1)
    local sig_b1 = util.error_signature(go_pkg_b_1)
    local sig_a2 = util.error_signature(go_pkg_a_2)

    assert_true(sig_a1 ~= sig_b1, "same Go test name failing in two different packages MUST have different signatures")
    assert_eq(sig_a1, sig_a2, "same Go package + same failing test with different timing/coverage/passing pkgs MUST match")

    -- Verify thrashing breaker does NOT false-trip on pkg/auth -> pkg/admin, and DOES trip on consecutive pkg/auth -> pkg/auth
    local cfg = { settings = { thrash_repeat_limit = 2 } }
    local task_diff = { id = "T1", error_signatures = {} }
    local t1, _ = verify.record_failure_and_check_thrash(task_diff, sig_a1, cfg)
    local t2, _ = verify.record_failure_and_check_thrash(task_diff, sig_b1, cfg)
    assert_eq(t1, false, "1st failure in pkg/auth does not trip")
    assert_eq(t2, false, "different failure in pkg/admin must NOT trip thrash")

    local task_same = { id = "T2", error_signatures = {} }
    local s1, _ = verify.record_failure_and_check_thrash(task_same, sig_a1, cfg)
    local s2, cnt2 = verify.record_failure_and_check_thrash(task_same, sig_a2, cfg)
    assert_eq(s1, false, "1st failure in pkg/auth does not trip")
    assert_eq(s2, true, "2nd consecutive failure in pkg/auth trips thrash")
    assert_eq(cnt2, 2, "repeat count is 2")

    -- Multi-package failure order invariance (auth then admin == admin then auth)
    local go_both_1 = table.concat({
      "--- FAIL: TestAuth (0.01s)",
      "FAIL",
      "FAIL\texample.com/app/pkg/auth\t0.015s",
      "--- FAIL: TestAuth (0.02s)",
      "FAIL",
      "FAIL\texample.com/app/pkg/admin\t0.025s",
    }, "\n")
    local go_both_2 = table.concat({
      "--- FAIL: TestAuth (0.05s)",
      "FAIL",
      "FAIL\texample.com/app/pkg/admin\t0.060s",
      "--- FAIL: TestAuth (0.04s)",
      "FAIL",
      "FAIL\texample.com/app/pkg/auth\t0.050s",
    }, "\n")
    assert_eq(util.error_signature(go_both_1), util.error_signature(go_both_2), "multi-package Go failures are order-invariant")
    assert_true(util.error_signature(go_both_1) ~= sig_a1, "both packages failing differs from only pkg/auth failing")

    -- Fallback without package summary line still normalizes duration (including minutes)
    local go_nopkg_1 = "--- FAIL: TestAuth (0.01s)\n"
    local go_nopkg_2 = "--- FAIL: TestAuth (1m2.34s)\n"
    assert_eq(util.error_signature(go_nopkg_1), util.error_signature(go_nopkg_2), "package-less Go test failure falls back to test name with normalized duration")
  end)

  -- 30. Round 3v4 F1 regression: modifying accept_cmd while review (or awaiting_conductor) is in flight
  --     must invalidate stale results via contract_version/needs_reverify and re-run new accept_cmd
  --     instead of falling back to legacy reviewed_tree collection and committing/merging.
  test("failure_budget: in-flight review pass after accept_cmd plan change re-verifies instead of committing or merging", function()
    -- Part A: In-flight review completes with pass after CR changes accept_cmd from true -> false
    local tmp = H.tmpdir("wf-t4-r3v4-f1-inflight")
    local ctx = make_worktree_fixture(tmp, "r3v4f1inflight", {
      max_total_invocations = 20,
      max_run_seconds = 3600,
    })
    local spawned = stub_daemon_io()

    assert_true(util.write_file(util.join_path(ctx.wt_dir, "src/app.lua"), "return 777\n"))
    util.mkdir_p(ctx.tdir)
    assert_true(util.atomic_write(util.join_path(ctx.tdir, "result-1.md"), "# Round 1 done\n"))
    assert_true(state.save(ctx.rdir, ctx.st))

    local demand_sha_before = util.trim((rex.exec({ "git", "-C", ctx.clone_dir, "rev-parse", ctx.st.branch }) or {}).stdout or "")

    -- Step 1: accept_cmd ("true") passes -> spawns review run (in-flight)
    daemon.handle_code_done(ctx, { task_id = "T1", round = 1, role = "code_simple" })
    assert_eq(ctx.st.tasks.T1.status, "reviewing", "T1 entered reviewing")
    local rev_run = find_active_by_phase(ctx.st, "review")
    assert_true(rev_run ~= nil, "in-flight review run active")
    assert_eq(rev_run.contract_version, 1, "review run stamped with contract_version=1")
    assert_true(ctx.st.tasks.T1.reviewed_tree ~= nil, "reviewed_tree set for v1")

    -- Step 2: While review is still running, CR updates accept_cmd from "true" to "false" and unfreezes
    run_main_cmd(ctx.iso_repo, { cmd = "cr", run_dir = ctx.rdir, reason = "stricter accept check", impacted = "T1" })
    assert_true(util.write_json(util.join_path(ctx.rdir, "02-plan.json"), {
      tasks = {
        {
          id = "T1",
          title = "Implement feature",
          description = "Demo task description",
          complexity = "simple",
          depends_on = {},
          owns = { "src/app.lua" },
          test_points = { "handles bounds" },
          accept_cmd = "false",
        },
      },
    }, true))
    run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "unfreeze" })

    local disk_mid = assert(state.load(ctx.rdir))
    assert_eq(disk_mid.tasks.T1.contract_version, 2, "contract_version bumped to 2")
    assert_eq(disk_mid.tasks.T1.needs_reverify, true, "needs_reverify set on in-flight reviewing task")
    assert_eq(disk_mid.tasks.T1.reviewed_tree, nil, "stale reviewed_tree cleared")

    -- Step 3: Stale in-flight review returns PASS
    util.mkdir_p(util.dirname(rev_run.log_path))
    assert_true(util.atomic_write(rev_run.log_path, ""))
    assert_true(util.write_json(rev_run.out_file, {
      verdict = "pass",
      summary = "stale v1 review passed",
      test_coverage_ok = true,
      findings = {},
    }, true))
    assert_true(util.write_json(rev_run.meta_path, {
      status = "done",
      role = "review",
      task_id = "T1",
      exit_code = 0,
      started_at = 100,
      ended_at = 110,
      duration_seconds = 10,
    }, true))

    local ran_cmds = {}
    local real_check = verify.run_shell_check
    local restore_chk = H.stub(verify, "run_shell_check", function(cwd, cmd, log_path, timeout_sec)
      ran_cmds[#ran_cmds + 1] = cmd
      return real_check(cwd, cmd, log_path, timeout_sec)
    end)
    daemon.reconcile_once(ctx)
    restore_chk()

    local demand_sha_after = util.trim((rex.exec({ "git", "-C", ctx.clone_dir, "rev-parse", ctx.st.branch }) or {}).stdout or "")
    assert_eq(demand_sha_after, demand_sha_before, "demand branch MUST NOT advance when stale review passes after accept_cmd changed to false")
    assert_true(ctx.st.tasks.T1.status ~= "done", "T1 must NOT be marked done")
    assert_eq(ctx.st.tasks.T1.merged_sha, nil, "T1 must NOT have merged_sha")
    assert_eq(#ran_cmds, 1, "new accept_cmd must be re-executed")
    assert_eq(ran_cmds[1], "false", "re-executed the updated accept_cmd")
    assert_eq(ctx.st.tasks.T1.round, 2, "failing new accept_cmd transitions to rework round 2")
    assert_true(find_active_by_phase(ctx.st, "code") ~= nil, "rework coding run spawned instead of merging")

    -- Part B: Task parked in awaiting_conductor (triage) must re-verify instead of resuming stale triage
    local tmp2 = H.tmpdir("wf-t4-r3v4-f1-awaiting")
    local ctx2 = make_worktree_fixture(tmp2, "r3v4f1awaiting", {
      max_total_invocations = 20,
      max_run_seconds = 3600,
    })
    stub_daemon_io()
    assert_true(util.write_file(util.join_path(ctx2.wt_dir, "src/app.lua"), "return 778\n"))
    util.mkdir_p(ctx2.tdir)
    assert_true(util.atomic_write(util.join_path(ctx2.tdir, "result-1.md"), "# R1\n"))
    local cand2 = assert(git.candidate_tree(ctx2.wt_dir, ctx2.st.tasks.T1.base_sha, nil, { tree_only = true }))
    ctx2.st.conductor_paused = true
    ctx2.st.conductor_profile_locked = "claude_opus"
    ctx2.st.freeze_dispatch = true
    ctx2.st.tasks.T1.status = "awaiting_conductor"
    ctx2.st.tasks.T1.awaiting_step = "triage"
    ctx2.st.tasks.T1.awaiting_round = 1
    ctx2.st.tasks.T1.awaiting_prompt = "STALE AWAITING TRIAGE PROMPT"
    ctx2.st.tasks.T1.awaiting_contract_version = 1
    ctx2.st.tasks.T1.contract_version = 1
    ctx2.st.tasks.T1.reviewed_tree = cand2.tree
    assert_true(state.save(ctx2.rdir, ctx2.st))

    local plan_b = util.join_path(ctx2.rdir, "02-plan.json")
    assert_true(util.write_json(plan_b, {
      tasks = {
        {
          id = "T1",
          title = "Implement feature",
          description = "Demo task description",
          complexity = "simple",
          depends_on = {},
          owns = { "src/app.lua" },
          test_points = { "handles bounds" },
          accept_cmd = "false",
        },
      },
    }, true))
    run_main_cmd(ctx2.iso_repo, { cmd = "load-plan", run_dir = ctx2.rdir, plan_path = plan_b })
    run_main_cmd(ctx2.iso_repo, { cmd = "resolve", run_dir = ctx2.rdir, action = "resume_conductor", ensure_daemon = false })

    local ran_cmds2 = {}
    local restore_chk2 = H.stub(verify, "run_shell_check", function(cwd, cmd, log_path, timeout_sec)
      ran_cmds2[#ran_cmds2 + 1] = cmd
      return real_check(cwd, cmd, log_path, timeout_sec)
    end)
    daemon.reconcile_once(ctx2)
    restore_chk2()

    assert_eq(#ran_cmds2, 1, "awaiting_conductor task must re-run updated accept_cmd")
    assert_eq(ran_cmds2[1], "false", "ran updated failing accept_cmd")
    assert_true(find_active_by_phase(ctx2.st, "triage") == nil, "must NOT dispatch stale triage")
    assert_true(ctx2.st.tasks.T1.status ~= "done", "must NOT commit or merge")
  end)

  -- 31. Round 3v4 F2 regression: CR adding a new task while summary is paused on budget
  --     must keep completed tasks as done, clear stale summary budget_blocked_run, roll stage back to working,
  --     and execute the new task before any summary or auto push-back.
  test("failure_budget: CR adding new task during summary budget pause preserves done tasks and blocks premature summary", function()
    local tmp = H.tmpdir("wf-t4-r3v4-f2-summary")
    local ctx = make_worktree_fixture(tmp, "r3v4f2summary", {
      max_total_invocations = 1,
      max_run_seconds = 3600,
      auto_push_back_on_complete = true,
      force_auto_push_back = true,
    })
    local spawned = stub_daemon_io()

    -- T1 is already completed and merged; total_invocations=1 hits budget limit right before summary
    ctx.st.stage = "working"
    ctx.st.total_invocations = 1
    ctx.st.tasks.T1.status = "done"
    ctx.st.tasks.T1.round = 1
    ctx.st.tasks.T1.merged_sha = ctx.st.tasks.T1.base_sha
    assert_true(state.save(ctx.rdir, ctx.st))

    -- Step 1: reconcile_once enters summary stage and hits budget gate (recording run-level budget_blocked_run)
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.stage, "summary", "entered summary stage")
    assert_eq(ctx.st.waiting_kind, "budget", "summary paused at budget gate")
    assert_true(ctx.st.budget_blocked_run ~= nil and ctx.st.budget_blocked_run.phase == "summary", "run-level summary budget_blocked_run recorded")
    assert_eq(#spawned, 0, "summary blocked by budget")

    -- Step 2: While paused at summary budget gate, CR adds new task T2 and unfreezes
    run_main_cmd(ctx.iso_repo, { cmd = "cr", run_dir = ctx.rdir, reason = "add follow-up task T2", impacted = "T1" })
    assert_true(util.write_json(util.join_path(ctx.rdir, "02-plan.json"), {
      tasks = {
        {
          id = "T1",
          title = "Implement feature",
          description = "Demo task description",
          complexity = "simple",
          depends_on = {},
          owns = { "src/app.lua" },
          test_points = { "handles bounds" },
          accept_cmd = "true",
        },
        {
          id = "T2",
          title = "Add follow-up coverage",
          description = "New task added during summary pause",
          complexity = "simple",
          depends_on = { "T1" },
          owns = { "tests/test_app.lua" },
          test_points = { "new coverage passes" },
          accept_cmd = "true",
        },
      },
    }, true))

    local unf = run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "unfreeze" })
    assert_eq(unf.ok, true, "unfreeze succeeded")

    local disk_after_unf = assert(state.load(ctx.rdir))
    assert_eq(disk_after_unf.tasks.T1.status, "done", "T1 MUST remain done (not reset to pending)")
    assert_eq(disk_after_unf.tasks.T1.round, 1, "T1 round preserved")
    assert_eq(disk_after_unf.tasks.T1.merged_sha, ctx.st.tasks.T1.merged_sha, "T1 merged_sha preserved")
    assert_eq(disk_after_unf.tasks.T2.status, "pending", "new task T2 added as pending")
    assert_eq(disk_after_unf.stage, "working", "stage rolled back from summary to working")
    assert_eq(disk_after_unf.budget_blocked_run, nil, "stale summary budget_blocked_run cleared")

    -- Step 3: extend_budget and reconcile using the pre-CR in-memory ctx (verifying merge_control_updates too)
    local ext = run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "extend_budget" })
    assert_eq(ext.ok, true, "extend_budget succeeded")

    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.stage, "working", "daemon memory stage rolled back to working")
    assert_eq(ctx.st.budget_blocked_run, nil, "daemon memory cleared stale summary budget_blocked_run")
    assert_true(ctx.st.pushed_back ~= true, "must NOT auto push-back before T2 completes")
    assert_true(find_active_by_phase(ctx.st, "summary") == nil, "must NOT launch summary while T2 is unfinished")
    assert_eq(ctx.st.tasks.T1.status, "done", "T1 remains done in daemon memory")
    assert_eq(ctx.st.tasks.T2.status, "working", "T2 dispatched for coding")
    local t2_code = find_active_by_phase(ctx.st, "code")
    assert_true(t2_code ~= nil and t2_code.task_id == "T2", "active coding run is for T2")

    -- Step 4: Defensive 1d guard: even if state still had stage=summary + budget_blocked_run=summary
    --         while T2 is pending, 1d must invalidate summary and dispatch T2 instead.
    ctx.st.active_runs = {}
    ctx.st.stage = "summary"
    ctx.st.tasks.T2.status = "pending"
    ctx.st.tasks.T2.round = 0
    ctx.st.budget_blocked_run = {
      role = "summary",
      phase = "summary",
      round = 1,
      cwd = ctx.clone_dir,
      access = "read-only",
      prompt = "STALE SUMMARY PROMPT",
    }
    ctx.st.waiting_human = false
    run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "extend_budget" })
    assert_true(state.save(ctx.rdir, ctx.st))

    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.stage, "working", "1d guard rolled stage back to working when not all_done")
    assert_eq(ctx.st.budget_blocked_run, nil, "1d guard cleared stale summary budget_blocked_run")
    assert_true(find_active_by_phase(ctx.st, "summary") == nil, "1d guard refused to spawn summary")
    assert_eq(ctx.st.tasks.T2.status, "working", "T2 dispatched after 1d guard cleared summary")
  end)

  -- 32. Round 3v4 F3 regression: plan/spec updates during coding budget pause AND review re-verification
  --     regenerate task.md from the latest task definition & spec_path while preserving rework context,
  --     round number, and worktree.
  test("failure_budget: plan update during coding budget pause and review reverify regenerates task.md with preserved context", function()
    -- Part A: Coding paused on budget after unfreeze (carries round-1 result & test-log context)
    local tmp = H.tmpdir("wf-t4-r3v4-f3-code")
    local ctx = make_worktree_fixture(tmp, "r3v4f3code", {
      max_total_invocations = 1,
      max_run_seconds = 3600,
    })
    local spawned = stub_daemon_io()

    util.mkdir_p(ctx.tdir)
    local res1_path = util.join_path(ctx.tdir, "result-1.md")
    local log1_path = util.join_path(ctx.tdir, "test-1.log")
    assert_true(util.atomic_write(res1_path, "# R1\nNEEDS_SPEC_CHANGE: expand owns and description\n"))
    ctx.st.tasks.T1.accept_cmd = "false"
    ctx.st.total_invocations = 1 -- round 2 coding dispatch will hit budget limit after writing initial task.md
    assert_true(state.save(ctx.rdir, ctx.st))

    daemon.handle_code_done(ctx, { task_id = "T1", round = 1, role = "code_simple" })
    assert_eq(ctx.st.waiting_kind, "spec_change", "R1 halted at spec_change")
    run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "unfreeze" })

    -- Reconcile dispatches round 2 coding -> writes old task.md -> hits budget gate
    daemon.reconcile_once(ctx)
    assert_eq(#spawned, 0, "round 2 coding blocked by budget")
    assert_eq(ctx.st.waiting_kind, "budget", "entered budget gate on round 2 coding")
    assert_eq(ctx.st.tasks.T1.round, 2, "coding round is 2")
    assert_true(ctx.st.tasks.T1.budget_blocked_run ~= nil and ctx.st.tasks.T1.budget_blocked_run.phase == "code", "blocked coding saved")

    -- During coding budget pause, CR updates 01-spec.md and 02-plan.json
    run_main_cmd(ctx.iso_repo, { cmd = "cr", run_dir = ctx.rdir, reason = "update coding brief", impacted = "T1" })
    assert_true(util.atomic_write(util.join_path(ctx.rdir, "01-spec.md"), "# Spec v2 updated\n"))
    assert_true(util.write_json(util.join_path(ctx.rdir, "02-plan.json"), {
      tasks = {
        {
          id = "T1",
          title = "Updated Feature Title",
          description = "UPDATED_CODE_DESCRIPTION_V2",
          complexity = "complex",
          depends_on = {},
          owns = { "src/app.lua", "tests/test_app.lua" },
          test_points = { "UPDATED_CODE_TEST_POINT" },
          accept_cmd = "echo UPDATED_CODE_ACCEPT",
        },
      },
    }, true))
    run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "unfreeze" })
    run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "extend_budget" })

    daemon.reconcile_once(ctx)
    assert_eq(#spawned, 1, "round 2 coding resumed after extend_budget")
    assert_eq(ctx.st.tasks.T1.round, 2, "coding round preserved as 2 (NOT incremented to 3)")
    assert_eq(ctx.st.tasks.T1.worktree_dir, ctx.wt_dir, "worktree preserved")
    local code_run = find_active_by_phase(ctx.st, "code")
    assert_true(code_run ~= nil, "active coding run spawned")
    assert_eq(code_run.role, "code_complex", "role updated to match new complexity")
    assert_true(tostring(code_run.prompt):find(tostring(ctx.st.spec_path), 1, true) ~= nil, "code prompt references updated spec_path")

    local brief_code = util.read_file(util.join_path(ctx.tdir, "task.md")) or ""
    assert_true(brief_code:find("Updated Feature Title", 1, true) ~= nil, "code task.md has updated title")
    assert_true(brief_code:find("UPDATED_CODE_DESCRIPTION_V2", 1, true) ~= nil, "code task.md has updated description")
    assert_true(brief_code:find("src/app.lua, tests/test_app.lua", 1, true) ~= nil, "code task.md has updated owns")
    assert_true(brief_code:find("UPDATED_CODE_TEST_POINT", 1, true) ~= nil, "code task.md has updated test_points")
    assert_true(brief_code:find("echo UPDATED_CODE_ACCEPT", 1, true) ~= nil, "code task.md has updated accept_cmd")
    assert_true(brief_code:find(res1_path, 1, true) ~= nil, "code task.md preserves round-1 result path")
    assert_true(brief_code:find(log1_path, 1, true) ~= nil, "code task.md preserves round-1 test log path")

    -- Part B: Review paused on budget -> CR changes plan -> needs_reverify regenerates task.md
    --         before spawning fresh review, preserving current-round rework context.
    local tmp2 = H.tmpdir("wf-t4-r3v4-f3-reverify")
    local ctx2 = make_worktree_fixture(tmp2, "r3v4f3reverify", {
      max_total_invocations = 1,
      max_run_seconds = 3600,
    })
    local spawned2 = stub_daemon_io()
    util.mkdir_p(ctx2.tdir)
    assert_true(util.write_file(util.join_path(ctx2.wt_dir, "src/app.lua"), "return 303\n"))
    assert_true(util.atomic_write(util.join_path(ctx2.tdir, "result-2.md"), "# R2 done\n"))
    local old_brief_path = util.join_path(ctx2.tdir, "task.md")
    assert_true(util.atomic_write(old_brief_path, "# Task T1: STALE_OLD_BRIEF\n- Owns: src/app.lua\n"))
    ctx2.st.total_invocations = 1
    ctx2.st.tasks.T1.round = 2
    ctx2.st.tasks.T1.current_brief_round = 2
    ctx2.st.tasks.T1.current_brief_context = "Previous context: " .. util.join_path(ctx2.tdir, "result-1.md") .. " & " .. util.join_path(ctx2.tdir, "test-1.log")
    assert_true(state.save(ctx2.rdir, ctx2.st))

    -- Review hits budget gate
    daemon.handle_code_done(ctx2, { task_id = "T1", round = 2, role = "code_simple" })
    assert_eq(ctx2.st.waiting_kind, "budget", "review blocked on budget")

    -- CR updates owns, description, test_points, accept_cmd
    run_main_cmd(ctx2.iso_repo, { cmd = "cr", run_dir = ctx2.rdir, reason = "update review scope", impacted = "T1" })
    assert_true(util.write_json(util.join_path(ctx2.rdir, "02-plan.json"), {
      tasks = {
        {
          id = "T1",
          title = "Reverified Title",
          description = "UPDATED_REVIEW_DESCRIPTION_V2",
          complexity = "simple",
          depends_on = {},
          owns = { "src/app.lua", "tests/test_app.lua" },
          test_points = { "UPDATED_REVIEW_TP_V2" },
          accept_cmd = "echo UPDATED_REVIEW_ACCEPT_OK",
        },
      },
    }, true))
    run_main_cmd(ctx2.iso_repo, { cmd = "resolve", run_dir = ctx2.rdir, action = "unfreeze" })
    run_main_cmd(ctx2.iso_repo, { cmd = "resolve", run_dir = ctx2.rdir, action = "extend_budget" })

    daemon.reconcile_once(ctx2)
    assert_eq(#spawned2, 1, "fresh review spawned after re-verification")
    assert_eq(ctx2.st.tasks.T1.round, 2, "round preserved as 2")
    assert_eq(ctx2.st.tasks.T1.status, "reviewing", "task entered reviewing")

    local brief_rev = util.read_file(old_brief_path) or ""
    assert_true(brief_rev:find("STALE_OLD_BRIEF", 1, true) == nil, "stale brief replaced before fresh review")
    assert_true(brief_rev:find("Reverified Title", 1, true) ~= nil, "review task.md has updated title")
    assert_true(brief_rev:find("UPDATED_REVIEW_DESCRIPTION_V2", 1, true) ~= nil, "review task.md has updated description")
    assert_true(brief_rev:find("src/app.lua, tests/test_app.lua", 1, true) ~= nil, "review task.md has updated owns")
    assert_true(brief_rev:find("UPDATED_REVIEW_TP_V2", 1, true) ~= nil, "review task.md has updated test_points")
    assert_true(brief_rev:find("echo UPDATED_REVIEW_ACCEPT_OK", 1, true) ~= nil, "review task.md has updated accept_cmd")
    assert_true(brief_rev:find("result-1.md", 1, true) ~= nil, "review task.md preserves round-1 result context")
    assert_true(brief_rev:find("test-1.log", 1, true) ~= nil, "review task.md preserves round-1 test log context")
  end)

  -- 33. Round 3v4 F4 regression: adding an unfinished prerequisite dependency during budget pause
  --     blocks T1 from resuming/merging before T2 finishes, while allowing T2 to schedule without deadlock
  --     even under max_parallel_tasks=1, overlapping owns, and lockfile flags.
  test("failure_budget: budget resume enforces new prerequisite depends_on, owns, lockfiles, and slots without deadlocking prerequisite", function()
    local tmp = H.tmpdir("wf-t4-r3v4-f4-dep")
    local ctx = make_worktree_fixture(tmp, "r3v4f4dep", {
      max_parallel_tasks = 1,
      max_total_invocations = 1,
      max_run_seconds = 3600,
    })
    local spawned = stub_daemon_io()

    -- T1 touches a lockfile AND owns src/app.lua; hits budget gate on review with uncommitted work in slot 1
    local t1_file = util.join_path(ctx.wt_dir, "src/app.lua")
    local t1_content = "return 't1-budget-paused-work'\n"
    assert_true(util.write_file(t1_file, t1_content))
    util.mkdir_p(ctx.tdir)
    assert_true(util.atomic_write(util.join_path(ctx.tdir, "result-1.md"), "# R1 done\n"))
    ctx.st.total_invocations = 1
    ctx.st.tasks.T1.owns = { "src/app.lua", "package-lock.json" }
    ctx.st.tasks.T1.touches_lockfile = true
    assert_true(state.save(ctx.rdir, ctx.st))

    daemon.handle_code_done(ctx, { task_id = "T1", round = 1, role = "code_simple" })
    assert_eq(ctx.st.waiting_kind, "budget", "T1 paused at review budget gate")
    assert_true(ctx.st.tasks.T1.budget_blocked_run ~= nil and ctx.st.tasks.T1.budget_blocked_run.phase == "review", "review blocked")

    -- CR adds prerequisite T2 (overlapping owns src/app.lua!) and ONLY changes T1.depends_on = { "T2" }
    run_main_cmd(ctx.iso_repo, { cmd = "cr", run_dir = ctx.rdir, reason = "add prerequisite T2 before T1", impacted = "T1" })
    assert_true(util.write_json(util.join_path(ctx.rdir, "02-plan.json"), {
      tasks = {
        {
          id = "T1",
          title = "Implement feature",
          description = "Demo task description",
          complexity = "simple",
          depends_on = { "T2" },
          owns = { "src/app.lua", "package-lock.json" },
          test_points = { "handles bounds" },
          accept_cmd = "true",
        },
        {
          id = "T2",
          title = "Prerequisite refactor",
          description = "Must finish before T1",
          complexity = "simple",
          depends_on = {},
          owns = { "src/app.lua" },
          test_points = { "refactor ok" },
          accept_cmd = "true",
        },
      },
    }, true))
    run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "unfreeze" })

    local after_unf = assert(state.load(ctx.rdir))
    assert_eq(after_unf.tasks.T1.needs_reverify, true, "depends_on change alone must trigger contract invalidation & needs_reverify")
    assert_eq(after_unf.tasks.T1.budget_blocked_run, nil, "stale review budget_blocked_run cleared")

    -- Extend budget generously (+5 invocations across multiple extensions)
    for _ = 1, 5 do
      run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "extend_budget" })
    end

    -- Tick 1: T1 MUST wait for T2; T2 MUST get scheduled despite max_parallel_tasks=1, overlapping owns & T1 lockfile!
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.tasks.T1.status, "waiting", "T1 stays parked until prerequisite T2 finishes")
    assert_eq(ctx.st.tasks.T1.needs_reverify, true, "T1 preserves needs_reverify while waiting for T2")
    assert_eq(ctx.st.tasks.T1.worktree_slot, 1, "T1 retains worktree_slot 1")
    assert_eq(ctx.st.tasks.T2.status, "working", "prerequisite T2 dispatched without deadlock")
    assert_eq(ctx.st.tasks.T2.worktree_slot, 2, "T2 allocated separate slot 2")
    assert_eq(util.read_file(t1_file), t1_content, "T1 worktree slot 1 content untouched")
    assert_eq(#spawned, 1, "only T2 coding spawned")

    -- Tick 2: Once T2 completes, T1 resumes re-verification at round 1 and enters fresh review
    ctx.st.active_runs = {}
    ctx.st.tasks.T2.status = "done"
    ctx.st.tasks.T2.merged_sha = ctx.st.tasks.T1.base_sha
    assert_true(state.save(ctx.rdir, ctx.st))

    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.tasks.T1.round, 1, "T1 kept round 1 (no re-coding)")
    assert_eq(ctx.st.tasks.T1.status, "reviewing", "T1 resumed re-verification and entered fresh review after T2 finished")
    assert_eq(ctx.st.tasks.T1.needs_reverify, nil, "needs_reverify cleared once re-verified")
    assert_eq(#spawned, 2, "T1 fresh review spawned")

    -- Part B: Coding budget pause with new prerequisite also waits for T2 before resuming T1 coding
    local tmp2 = H.tmpdir("wf-t4-r3v4-f4-code-dep")
    local ctx2 = make_worktree_fixture(tmp2, "r3v4f4codedep", {
      max_parallel_tasks = 1,
      max_total_invocations = 1,
      max_run_seconds = 3600,
    })
    local spawned2 = stub_daemon_io()
    ctx2.st.total_invocations = 1
    ctx2.st.tasks.T1.status = "waiting"
    ctx2.st.tasks.T1.round = 1
    ctx2.st.tasks.T1.budget_blocked_run = {
      task_id = "T1",
      role = "code_simple",
      phase = "code",
      round = 1,
      attempt = 1,
      cwd = ctx2.wt_dir,
      prompt = "OLD CODE PROMPT",
    }
    state.set_waiting(ctx2.st, "budget", "total invocation budget exceeded (1/1)", { "extend_budget", "abort" }, "T1")
    assert_true(state.save(ctx2.rdir, ctx2.st))

    run_main_cmd(ctx2.iso_repo, { cmd = "cr", run_dir = ctx2.rdir, reason = "prereq T2 for coding T1", impacted = "T1" })
    assert_true(util.write_json(util.join_path(ctx2.rdir, "02-plan.json"), {
      tasks = {
        {
          id = "T1",
          title = "Implement feature",
          description = "Demo task description",
          complexity = "simple",
          depends_on = { "T2" },
          owns = { "src/app.lua" },
          test_points = { "handles bounds" },
          accept_cmd = "true",
        },
        {
          id = "T2",
          title = "Prereq",
          description = "Prereq task",
          complexity = "simple",
          depends_on = {},
          owns = { "src/app.lua" },
          test_points = { "ok" },
          accept_cmd = "true",
        },
      },
    }, true))
    run_main_cmd(ctx2.iso_repo, { cmd = "resolve", run_dir = ctx2.rdir, action = "unfreeze" })
    for _ = 1, 3 do
      run_main_cmd(ctx2.iso_repo, { cmd = "resolve", run_dir = ctx2.rdir, action = "extend_budget" })
    end

    daemon.reconcile_once(ctx2)
    assert_eq(ctx2.st.tasks.T1.status, "waiting", "T1 coding stays parked until T2 finishes")
    assert_true(ctx2.st.tasks.T1.budget_blocked_run ~= nil and ctx2.st.tasks.T1.budget_blocked_run.phase == "code", "T1 preserves code budget_blocked_run")
    assert_eq(ctx2.st.tasks.T2.status, "working", "T2 dispatched first")

    ctx2.st.active_runs = {}
    ctx2.st.tasks.T2.status = "done"
    assert_true(state.save(ctx2.rdir, ctx2.st))
    daemon.reconcile_once(ctx2)
    assert_eq(ctx2.st.tasks.T1.status, "working", "T1 resumed coding once T2 completed")
    assert_eq(ctx2.st.tasks.T1.round, 1, "T1 kept round 1")
    assert_eq(#spawned2, 2, "T1 coding spawned after T2 completed")
  end)

  -- 34. Round 3v4 F5 regression: a crash right after Step 1d saves pre-reverify state (clearing needs_reverify)
  --     must leave status='verifying' on disk so daemon restart recovers directly into verification at the same round
  --     without entering stalled or rolling back to re-coding.
  test("failure_budget: simulated crash right after pre-reverify state save recovers directly into verification without stalling or re-coding", function()
    local tmp = H.tmpdir("wf-t4-r3v4-f5-crash")
    local ctx = make_worktree_fixture(tmp, "r3v4f5crash", {
      max_total_invocations = 1,
      max_run_seconds = 3600,
    })
    local spawned = stub_daemon_io()

    assert_true(util.write_file(util.join_path(ctx.wt_dir, "src/app.lua"), "return 555\n"))
    util.mkdir_p(ctx.tdir)
    assert_true(util.atomic_write(util.join_path(ctx.tdir, "result-1.md"), "# Round 1 done\n"))
    ctx.st.total_invocations = 1
    assert_true(state.save(ctx.rdir, ctx.st))

    -- Review hits budget gate -> CR changes accept_cmd -> unfreeze sets needs_reverify -> extend_budget clears waiting
    daemon.handle_code_done(ctx, { task_id = "T1", round = 1, role = "code_simple" })
    assert_eq(ctx.st.waiting_kind, "budget", "review paused on budget")

    run_main_cmd(ctx.iso_repo, { cmd = "cr", run_dir = ctx.rdir, reason = "update accept cmd", impacted = "T1" })
    assert_true(util.write_json(util.join_path(ctx.rdir, "02-plan.json"), {
      tasks = {
        {
          id = "T1",
          title = "Implement feature",
          description = "Updated for crash recovery test",
          complexity = "simple",
          depends_on = {},
          owns = { "src/app.lua" },
          test_points = { "crash recovery passes" },
          accept_cmd = "echo RECOVERED_ACCEPT_OK",
        },
      },
    }, true))
    run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "unfreeze" })
    run_main_cmd(ctx.iso_repo, { cmd = "resolve", run_dir = ctx.rdir, action = "extend_budget" })

    -- Inject a simulated daemon crash IMMEDIATELY after Step 1d persists clearing needs_reverify
    -- (before handle_code_done can execute a single line).
    local real_save = state.save
    local crashed_once = false
    local restore_save = H.stub(state, "save", function(rdir, st_arg, opts)
      local ok_s, err_s = real_save(rdir, st_arg, opts)
      if not crashed_once and st_arg and st_arg.tasks and st_arg.tasks.T1 and st_arg.tasks.T1.needs_reverify == nil then
        crashed_once = true
        error("SIMULATED_DAEMON_CRASH_BEFORE_HANDLE_CODE_DONE", 0)
      end
      return ok_s, err_s
    end)

    local ok_run, run_err = pcall(daemon.reconcile_once, ctx)
    restore_save()
    assert_eq(ok_run, false, "simulated crash interrupted reconcile_once right after pre-reverify save")
    assert_true(tostring(run_err):find("SIMULATED_DAEMON_CRASH_BEFORE_HANDLE_CODE_DONE", 1, true) ~= nil, "caught expected crash marker")
    assert_eq(#spawned, 0, "no pane spawned before crash")

    -- Verify disk state right after crash: status MUST already be 'verifying' (NOT 'waiting')!
    local disk_crash = assert(state.load(ctx.rdir))
    assert_eq(disk_crash.tasks.T1.status, "verifying", "pre-reverify save must atomically persist status='verifying'")
    assert_eq(disk_crash.tasks.T1.waiting_human, false, "waiting_human is false")
    assert_eq(disk_crash.tasks.T1.needs_reverify, nil, "needs_reverify cleared atomically with status='verifying'")
    assert_eq(disk_crash.tasks.T1.budget_blocked_run, nil, "budget_blocked_run cleared")
    assert_eq(disk_crash.tasks.T1.round, 1, "round preserved as 1")

    -- Simulate fresh daemon process restart from disk state
    local ctx_restart = {
      cfg = ctx.cfg,
      st = assert(state.load(ctx.rdir)),
      rdir = ctx.rdir,
    }
    daemon.reconcile_once(ctx_restart)

    assert_eq(ctx_restart.st.waiting_human, false, "restarted daemon must NOT enter stalled waiting gate")
    assert_true(ctx_restart.st.waiting_kind ~= "stalled", "waiting_kind must NOT be stalled")
    assert_eq(ctx_restart.st.tasks.T1.round, 1, "must NOT roll back to re-coding")
    assert_eq(ctx_restart.st.tasks.T1.status, "reviewing", "restarted daemon directly re-verified and entered reviewing")
    assert_eq(#spawned, 1, "fresh review spawned after crash recovery")
    assert_true(find_active_by_phase(ctx_restart.st, "review") ~= nil, "active run is review")
    local test1_log = util.read_file(util.join_path(ctx.tdir, "test-1.log")) or ""
    assert_true(test1_log:find("RECOVERED_ACCEPT_OK", 1, true) ~= nil, "updated accept_cmd executed on recovery")
  end)
end
