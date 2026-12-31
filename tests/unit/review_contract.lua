-- Unit tests for T3: strict review, triage, JSON shape preservation, and CLI terminal parsing.
-- Covers F006, F007, F068, F074 without touching live Rex sessions or real CLIs.

return function(H)
  local util = require("util")
  local verify = require("verify")
  local agent = require("agent")
  local state = require("state")
  local daemon = require("daemon")
  local rexc = require("rex_compat")
  local handoff = require("handoff")

  local test = H.test
  local assert_eq = H.assert_eq
  local assert_true = H.assert_true

  local function make_daemon_fixture(tmp, label)
    local cfg, info = H.make_cfg(tmp, { tag = label })
    local origin = H.git_repo(util.join_path(tmp, "repo-" .. label))
    local clone_dir = util.join_path(info.work_root, "proj-" .. label, "work-" .. label)
    local rdir = state.run_dir(cfg, "proj-" .. label, "work-" .. label)
    util.mkdir_p(rdir)
    util.mkdir_p(clone_dir)
    util.mkdir_p(util.join_path(clone_dir, ".git"))
    local wt_dir = util.join_path(info.work_root, "wt-" .. label)
    util.mkdir_p(wt_dir)

    local st = state.new_state{
      project = "proj-" .. label,
      work = "work-" .. label,
      origin_repo = origin,
      clone_dir = clone_dir,
      cloned = true,
      base_branch = "main",
      branch = "aiw/work-" .. label,
      docs_dir = "docs/work-" .. label,
      spec_path = util.join_path(rdir, "01-spec.md"),
      session_id = "stub-session",
    }
    st.stage = "working"
    st.task_order = { "T1" }
    st.tasks = {
      T1 = {
        id = "T1",
        title = "Demo task",
        description = "Demo",
        complexity = "simple",
        depends_on = {},
        owns = { "src/a.lua" },
        test_points = { "works" },
        accept_cmd = "true",
        status = "reviewing",
        round = 1,
        worktree_slot = 1,
        worktree_dir = wt_dir,
        task_branch = "aiw/work-" .. label .. "-T1",
        base_sha = "deadbeef",
        reviewed_tree = "cafebabe",
      },
    }
    assert_true(state.save(rdir, st))
    return { cfg = cfg, st = st, rdir = rdir, info = info, clone_dir = clone_dir, wt_dir = wt_dir }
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
    H.stub(rexc, "list_blocks", function() return {} end)
    H.stub(rexc, "block_exists", function() return false end)
    H.stub(handoff, "notify_conductor_if_needed", function() return true end)
    H.stub(handoff, "notify_conductor_completion", function() return true end)
    return spawned
  end

  -- 1. Strict review parsing: valid samples pass; deleting each required field, duplicate ids,
  --    and invalid severities are rejected identically for both structured tables and JSON text.
  test("review_contract: parse_review validates required fields, unique ids, severity, and matches across table & text", function()
    local valid_pass = H.sample_review_pass()
    local p_tbl, err_t = verify.parse_review(valid_pass)
    local p_txt, err_s = verify.parse_review(util.encode_json(valid_pass, false, verify.REVIEW_JSON_SHAPE))
    assert_true(p_tbl ~= nil, "table pass valid: " .. tostring(err_t))
    assert_true(p_txt ~= nil, "text pass valid: " .. tostring(err_s))
    assert_eq(p_tbl.verdict, "pass", "table verdict")
    assert_eq(p_txt.verdict, "pass", "text verdict")
    assert_eq(#p_tbl.findings, 0, "table findings empty")
    assert_eq(#p_txt.findings, 0, "text findings empty")

    local valid_changes = H.sample_review({
      findings = {
        { id = "F1", severity = "major", location = "src/a.lua:10", issue = "missing guard", suggestion = "add guard" },
        { id = "F2", severity = "nit", location = "src/a.lua:20", issue = "wording", suggestion = "clarify msg" },
      },
    })
    local c_tbl, ce1 = verify.parse_review(valid_changes)
    local c_txt, ce2 = verify.parse_review("```json\n" .. rex.json.encode(valid_changes) .. "\n```")
    assert_true(c_tbl ~= nil and c_txt ~= nil, "changes valid: " .. tostring(ce1) .. " / " .. tostring(ce2))
    assert_eq(#c_tbl.findings, 2, "table 2 findings")
    assert_eq(#c_txt.findings, 2, "text 2 findings")
    assert_eq(c_tbl.findings[1].id, c_txt.findings[1].id, "finding 1 id parity")
    assert_eq(c_tbl.findings[2].id, c_txt.findings[2].id, "finding 2 id parity")

    local function assert_both_rejected(bad_tbl, label)
      local r_tbl, e_tbl = verify.parse_review(bad_tbl)
      local encoded = rex.json.encode(bad_tbl)
      local r_txt, e_txt = verify.parse_review(encoded)
      assert_eq(r_tbl, nil, label .. " (structured table) must be rejected")
      assert_eq(r_txt, nil, label .. " (JSON text) must be rejected")
      assert_eq(e_tbl, e_txt, label .. " error message must match between table and text")
    end

    -- Delete each top-level required field one by one
    for _, field in ipairs({ "verdict", "summary", "test_coverage_ok", "findings" }) do
      local bad = util.deepcopy(valid_changes)
      bad[field] = nil
      assert_both_rejected(bad, "missing review." .. field)
    end

    -- Invalid top-level types/values
    local bad_verdict = util.deepcopy(valid_pass)
    bad_verdict.verdict = "approved"
    assert_both_rejected(bad_verdict, "invalid verdict")

    local bad_cov_type = util.deepcopy(valid_pass)
    bad_cov_type.test_coverage_ok = "true"
    assert_both_rejected(bad_cov_type, "non-boolean test_coverage_ok")

    local bad_summary_empty = util.deepcopy(valid_pass)
    bad_summary_empty.summary = "   "
    assert_both_rejected(bad_summary_empty, "blank summary")

    local bad_findings_obj = util.deepcopy(valid_pass)
    bad_findings_obj.findings = { id = "F1" }
    assert_both_rejected(bad_findings_obj, "findings non-array object")

    -- Delete each required finding field one by one
    for _, field in ipairs({ "id", "severity", "location", "issue", "suggestion" }) do
      local bad = util.deepcopy(valid_changes)
      bad.findings[1][field] = nil
      assert_both_rejected(bad, "missing finding." .. field)
    end

    -- Empty finding id
    local empty_id = util.deepcopy(valid_changes)
    empty_id.findings[1].id = "  "
    assert_both_rejected(empty_id, "blank finding id")

    -- Duplicate finding id
    local dup_id = util.deepcopy(valid_changes)
    dup_id.findings[2].id = "F1"
    assert_both_rejected(dup_id, "duplicate finding id")

    -- Invalid severity
    local bad_sev = util.deepcopy(valid_changes)
    bad_sev.findings[1].severity = "critical"
    assert_both_rejected(bad_sev, "invalid severity")

    -- Contradictory changes_requested with test_coverage_ok=true and empty findings
    local empty_changes = H.sample_review({
      verdict = "changes_requested",
      test_coverage_ok = true,
      findings = {},
    })
    assert_both_rejected(empty_changes, "changes_requested with empty findings")

    -- Verify daemon structured branch ALSO runs through parse_review (cannot bypass validation!)
    local tmp = H.tmpdir("wf-rev-bad-struct")
    local ctx = make_daemon_fixture(tmp, "badrev")
    local spawned = stub_daemon_io()
    local bad_structured = { verdict = "pass", summary = "missing test_coverage_ok", findings = {} }

    daemon.handle_review_done(ctx, {
      task_id = "T1",
      role = "review",
      phase = "review",
      round = 1,
      attempt = 1,
      cwd = ctx.wt_dir,
      prompt = "review prompt",
    }, { ok = true, structured = bad_structured, text = rex.json.encode(bad_structured) })

    assert_eq(#spawned, 1, "attempt 1 invalid structured review auto-retries once")
    assert_true(ctx.st.tasks.T1.status ~= "done", "invalid structured review must not merge")
    assert_eq(ctx.st.waiting_human, false, "attempt 1 retries before stopping at gate")

    daemon.handle_review_done(ctx, {
      task_id = "T1",
      role = "review",
      phase = "review",
      round = 1,
      attempt = 2,
      cwd = ctx.wt_dir,
      prompt = "review prompt",
    }, { ok = true, structured = bad_structured, text = rex.json.encode(bad_structured) })

    assert_eq(ctx.st.waiting_human, true, "attempt 2 invalid structured review stops at gate")
    assert_eq(ctx.st.waiting_kind, "error", "waiting_kind is error")
    assert_eq(ctx.st.tasks.T1.status, "waiting", "task set to waiting")
  end)

  -- 2. test_coverage_ok=false with empty findings synthesizes a major finding and enters triage (never merges directly)
  test("review_contract: test_coverage_ok=false with empty findings synthesizes major finding and routes to triage", function()
    local raw_tbl = H.sample_review_pass({ test_coverage_ok = false, findings = {} })
    local p_tbl, e1 = verify.parse_review(raw_tbl)
    local p_txt, e2 = verify.parse_review(util.encode_json(raw_tbl, false, verify.REVIEW_JSON_SHAPE))
    assert_true(p_tbl ~= nil and p_txt ~= nil, "parse failed: " .. tostring(e1) .. " / " .. tostring(e2))

    assert_eq(p_tbl.verdict, "changes_requested", "table verdict escalated to changes_requested")
    assert_eq(p_txt.verdict, "changes_requested", "text verdict escalated to changes_requested")
    assert_eq(#p_tbl.findings, 1, "table synthesized 1 finding")
    assert_eq(#p_txt.findings, 1, "text synthesized 1 finding")
    assert_eq(p_tbl.findings[1].severity, "major", "synthesized finding severity is major")
    assert_eq(p_txt.findings[1].severity, "major", "text synthesized finding severity is major")
    assert_eq(p_tbl.findings[1].id, p_txt.findings[1].id, "synthesized id matches between table and text")
    assert_true(util.trim(p_tbl.findings[1].id) ~= "", "synthesized id non-empty")
    assert_eq(#raw_tbl.findings, 0, "caller input table must not be mutated")

    -- Daemon routing: must enter triaging, NOT finish_and_merge_task!
    local tmp = H.tmpdir("wf-rev-cov-false")
    local ctx = make_daemon_fixture(tmp, "covfalse")
    local spawned = stub_daemon_io()

    daemon.handle_review_done(ctx, {
      task_id = "T1",
      role = "review",
      phase = "review",
      round = 1,
      attempt = 1,
      cwd = ctx.wt_dir,
      prompt = "review prompt",
    }, { ok = true, structured = raw_tbl, text = util.encode_json(raw_tbl, false, verify.REVIEW_JSON_SHAPE) })

    assert_eq(ctx.st.tasks.T1.status, "triaging", "task must enter triaging instead of merging")
    assert_eq(#spawned, 1, "triage run spawned")
    local review_path = util.join_path(state.task_dir(ctx.rdir, "T1"), "review-1.json")
    local archived = assert(util.read_json(review_path))
    assert_eq(archived.verdict, "changes_requested", "archived review verdict")
    assert_eq(#archived.findings, 1, "archived review contains synthesized major finding")
    assert_eq(archived.findings[1].severity, "major", "archived finding severity")

    -- Regression F1(a): test_coverage_ok=false with only an unrelated major business finding
    -- must still synthesize F-TEST-COVERAGE so rejecting the unrelated finding cannot bypass coverage triage.
    local unrelated_major = H.sample_review({
      verdict = "changes_requested",
      test_coverage_ok = false,
      findings = {
        { id = "F1", severity = "major", location = "src/a.lua:10", issue = "missing nil guard on config", suggestion = "add nil check" },
      },
    })
    local pm_tbl, em1 = verify.parse_review(unrelated_major)
    local pm_txt, em2 = verify.parse_review(rex.json.encode(unrelated_major))
    assert_true(pm_tbl ~= nil and pm_txt ~= nil, "unrelated major parse failed: " .. tostring(em1) .. " / " .. tostring(em2))
    assert_eq(#pm_tbl.findings, 2, "unrelated major must still synthesize F-TEST-COVERAGE (table)")
    assert_eq(#pm_txt.findings, 2, "unrelated major must still synthesize F-TEST-COVERAGE (text)")
    assert_eq(pm_tbl.findings[2].id, "F-TEST-COVERAGE", "synthesized id appended after unrelated major")
    assert_eq(pm_tbl.findings[2].severity, "major", "synthesized finding severity is major")
    local rejected_only_f1 = verify.parse_triage({
      decision = "pass",
      summary = "F1 is a false positive",
      spec_change_reason = nil,
      items = {
        { finding_id = "F1", action = "reject", reason = "false positive" },
      },
    }, pm_tbl)
    assert_eq(rejected_only_f1, nil, "triage rejecting only unrelated F1 without addressing F-TEST-COVERAGE must fail")

    -- Regression F1(b): test_coverage_ok=false with only a nit/minor finding under tests/ path
    -- (or a nit mentioning 'test') must still synthesize a major F-TEST-COVERAGE finding.
    local tests_nit = H.sample_review({
      verdict = "changes_requested",
      test_coverage_ok = false,
      findings = {
        { id = "F1", severity = "nit", location = "tests/unit/demo.lua:15", issue = "typo in comment", suggestion = "fix spelling" },
      },
    })
    local pn_tbl, en1 = verify.parse_review(tests_nit)
    local pn_txt, en2 = verify.parse_review(rex.json.encode(tests_nit))
    assert_true(pn_tbl ~= nil and pn_txt ~= nil, "tests nit parse failed: " .. tostring(en1) .. " / " .. tostring(en2))
    assert_eq(#pn_tbl.findings, 2, "tests/ nit must still synthesize F-TEST-COVERAGE (table)")
    assert_eq(#pn_txt.findings, 2, "tests/ nit must still synthesize F-TEST-COVERAGE (text)")
    assert_eq(pn_tbl.findings[2].id, "F-TEST-COVERAGE", "synthesized id appended after tests/ nit")
    assert_eq(pn_tbl.findings[2].severity, "major", "synthesized severity after tests/ nit")

    local nit_mentioning_test = H.sample_review({
      verdict = "changes_requested",
      test_coverage_ok = false,
      findings = {
        { id = "F1", severity = "minor", location = "tests/unit/demo.lua:20", issue = "test helper naming style", suggestion = "rename helper" },
      },
    })
    local pnm = assert(verify.parse_review(nit_mentioning_test))
    assert_eq(#pnm.findings, 2, "minor finding mentioning test must still synthesize major F-TEST-COVERAGE")

    -- Conversely, an explicit major/blocker test-coverage finding should NOT trigger a duplicate synthetic finding.
    local explicit_cov_major = H.sample_review({
      verdict = "changes_requested",
      test_coverage_ok = false,
      findings = {
        { id = "F1", severity = "major", location = "src/a.lua:10", issue = "缺少边界用例覆盖", suggestion = "补充测试断言" },
      },
    })
    local pcov = assert(verify.parse_review(explicit_cov_major))
    assert_eq(#pcov.findings, 1, "explicit major coverage finding should not be duplicated")
  end)

  -- 3. verdict=pass with blocker (or major) finding enters triage, never merges directly
  test("review_contract: verdict=pass with blocker finding escalates and enters triage", function()
    local blocker_rev = H.sample_review({
      verdict = "pass",
      test_coverage_ok = true,
      findings = {
        { id = "F1", severity = "blocker", location = "src/a.lua:1", issue = "data loss", suggestion = "fix atomic write" },
      },
    })
    local p_tbl, e1 = verify.parse_review(blocker_rev)
    local p_txt, e2 = verify.parse_review(rex.json.encode(blocker_rev))
    assert_true(p_tbl ~= nil and p_txt ~= nil, "parse failed: " .. tostring(e1) .. " / " .. tostring(e2))
    assert_eq(p_tbl.verdict, "changes_requested", "blocker escalates pass to changes_requested (table)")
    assert_eq(p_txt.verdict, "changes_requested", "blocker escalates pass to changes_requested (text)")

    local tmp = H.tmpdir("wf-rev-blocker")
    local ctx = make_daemon_fixture(tmp, "blocker")
    local spawned = stub_daemon_io()

    daemon.handle_review_done(ctx, {
      task_id = "T1",
      role = "review",
      phase = "review",
      round = 1,
      attempt = 1,
      cwd = ctx.wt_dir,
      prompt = "review prompt",
    }, { ok = true, structured = blocker_rev, text = rex.json.encode(blocker_rev) })

    assert_eq(ctx.st.tasks.T1.status, "triaging", "verdict=pass with blocker must route to triage")
    assert_eq(#spawned, 1, "triage spawned")

    -- Also verify verdict=pass with major finding escalates to changes_requested
    local major_rev = H.sample_review({
      verdict = "pass",
      test_coverage_ok = true,
      findings = {
        { id = "F1", severity = "major", location = "src/a.lua:2", issue = "missing guard", suggestion = "add guard" },
      },
    })
    local pm_tbl, em1 = verify.parse_review(major_rev)
    local pm_txt, em2 = verify.parse_review(rex.json.encode(major_rev))
    assert_true(pm_tbl ~= nil and pm_txt ~= nil, "major parse failed: " .. tostring(em1) .. " / " .. tostring(em2))
    assert_eq(pm_tbl.verdict, "changes_requested", "major escalates pass to changes_requested (table)")
    assert_eq(pm_txt.verdict, "changes_requested", "major escalates pass to changes_requested (text)")
  end)

  -- 4. Strict triage validation: missing id, empty items, duplicate id, extra id, unknown action, empty reason, missing review_data
  test("review_contract: parse_triage rejects missing/empty/duplicate/unknown ids, unknown action, blank reason, and missing review", function()
    local rev = H.sample_review({
      findings = {
        { id = "F1", severity = "major", location = "src/a.lua:10", issue = "bug 1", suggestion = "fix 1" },
        { id = "F2", severity = "minor", location = "src/a.lua:20", issue = "bug 2", suggestion = "fix 2" },
      },
    })

    local valid_tri = {
      decision = "rework",
      summary = "fix F1, reject F2",
      spec_change_reason = nil,
      items = {
        { finding_id = "F1", action = "fix", reason = "confirmed bug" },
        { finding_id = "F2", action = "reject", reason = "false positive" },
      },
    }
    local ok_t, err_t = verify.parse_triage(valid_tri, rev)
    assert_true(ok_t ~= nil, "valid triage accepted: " .. tostring(err_t))
    assert_eq(ok_t.decision, "rework", "valid triage decision")

    local function assert_triage_rejected(bad_tri, review_arg, label)
      local r1, e1 = verify.parse_triage(bad_tri, review_arg)
      local json_str = util.encode_json(bad_tri, false, verify.TRIAGE_JSON_SHAPE)
      local r2, e2 = verify.parse_triage(json_str, review_arg)
      assert_eq(r1, nil, label .. " (table) must be rejected")
      assert_eq(r2, nil, label .. " (text) must be rejected")
      assert_eq(e1, e2, label .. " error message parity")
    end

    -- Missing review_data
    assert_triage_rejected(valid_tri, nil, "nil review_data")
    assert_triage_rejected(valid_tri, {}, "review_data without findings")
    assert_triage_rejected(valid_tri, { findings = {} }, "review_data with empty findings")

    -- Missing one finding id (only F1, omitting F2)
    local missing_one = util.deepcopy(valid_tri)
    missing_one.items = { valid_tri.items[1] }
    assert_triage_rejected(missing_one, rev, "missing finding id F2")

    -- Empty items
    local empty_items = util.deepcopy(valid_tri)
    empty_items.items = {}
    assert_triage_rejected(empty_items, rev, "empty items")

    -- Duplicate finding id
    local dup_items = util.deepcopy(valid_tri)
    dup_items.items = {
      { finding_id = "F1", action = "fix", reason = "first" },
      { finding_id = "F1", action = "reject", reason = "duplicate" },
      { finding_id = "F2", action = "reject", reason = "ok" },
    }
    assert_triage_rejected(dup_items, rev, "duplicate finding id")

    -- Extra unknown finding id
    local extra_id = util.deepcopy(valid_tri)
    extra_id.items[#extra_id.items + 1] = { finding_id = "F99", action = "reject", reason = "unknown" }
    assert_triage_rejected(extra_id, rev, "extra unknown finding id")

    -- Unknown action
    local bad_action = util.deepcopy(valid_tri)
    bad_action.items[1].action = "defer"
    assert_triage_rejected(bad_action, rev, "unknown action")

    -- Empty / whitespace reason
    local empty_reason = util.deepcopy(valid_tri)
    empty_reason.items[2].reason = "   "
    assert_triage_rejected(empty_reason, rev, "blank reason")

    -- Daemon handle_triage_done rejects missing finding id on structured branch & never merges!
    local tmp = H.tmpdir("wf-tri-missing")
    local ctx = make_daemon_fixture(tmp, "trimiss")
    local spawned = stub_daemon_io()
    local review_path = util.join_path(state.task_dir(ctx.rdir, "T1"), "review-1.json")
    assert_true(util.write_json(review_path, rev, true, verify.REVIEW_JSON_SHAPE))
    ctx.st.tasks.T1.status = "triaging"

    daemon.handle_triage_done(ctx, {
      task_id = "T1",
      role = "triage",
      phase = "triage",
      round = 1,
      attempt = 1,
      cwd = ctx.wt_dir,
      prompt = "triage prompt",
    }, { ok = true, structured = missing_one, text = rex.json.encode(missing_one) })
    assert_eq(#spawned, 1, "invalid triage retries on attempt 1")
    assert_true(ctx.st.tasks.T1.status ~= "done", "invalid triage never merges")

    -- Missing review file on disk -> explicit error and stops immediately at gate without retrying
    os.remove(review_path)
    local spawned_before = #spawned
    daemon.handle_triage_done(ctx, {
      task_id = "T1",
      role = "triage",
      phase = "triage",
      round = 1,
      attempt = 1,
      cwd = ctx.wt_dir,
      prompt = "triage prompt",
    }, { ok = true, structured = valid_tri, text = rex.json.encode(valid_tri) })
    assert_eq(#spawned, spawned_before, "missing review file must not waste a triage retry")
    assert_eq(ctx.st.waiting_human, true, "missing review file stops at gate")
    assert_eq(ctx.st.waiting_kind, "error", "waiting_kind error")
    assert_true((ctx.st.waiting_reason or ""):find("review-1.json", 1, true) ~= nil, "reason mentions missing review file")
  end)

  -- 5. Triage authoritative decision recomputation & spec_change_reason backfill
  test("review_contract: parse_triage recomputes decision (all reject->pass, any fix->rework, needs_spec_change wins)", function()
    local rev = H.sample_review({
      findings = {
        { id = "F1", severity = "major", location = "a.lua:1", issue = "i1", suggestion = "s1" },
        { id = "F2", severity = "minor", location = "a.lua:2", issue = "i2", suggestion = "s2" },
      },
    })

    -- All reject, model mistakenly wrote decision="rework" and stale spec_change_reason -> recomputed to "pass" with nil spec_change_reason
    local all_rej, e1 = verify.parse_triage({
      decision = "rework",
      summary = "actually both are false positives",
      spec_change_reason = "stale reason",
      items = {
        { finding_id = "F1", action = "reject", reason = "false positive 1" },
        { finding_id = "F2", action = "reject", reason = "false positive 2" },
      },
    }, rev)
    assert_true(all_rej ~= nil, tostring(e1))
    assert_eq(all_rej.decision, "pass", "all reject recomputes to pass")
    assert_eq(all_rej.spec_change_reason, nil, "non-spec decision clears stale spec_change_reason")

    -- Contains fix, model mistakenly wrote decision="pass" -> recomputed to "rework"
    local with_fix, e2 = verify.parse_triage({
      decision = "pass",
      summary = "one fix needed",
      spec_change_reason = nil,
      items = {
        { finding_id = "F1", action = "fix", reason = "real regression" },
        { finding_id = "F2", action = "reject", reason = "nit" },
      },
    }, rev)
    assert_true(with_fix ~= nil, tostring(e2))
    assert_eq(with_fix.decision, "rework", "any fix recomputes to rework")

    -- Contains both fix and needs_spec_change, model wrote decision="rework" and null spec_change_reason -> needs_spec_change wins & backfills reason!
    local with_spec, e3 = verify.parse_triage({
      decision = "rework",
      summary = "spec contradiction",
      spec_change_reason = nil,
      items = {
        { finding_id = "F1", action = "fix", reason = "real bug" },
        { finding_id = "F2", action = "needs_spec_change", reason = "spec contradicts backward compatibility" },
      },
    }, rev)
    assert_true(with_spec ~= nil, tostring(e3))
    assert_eq(with_spec.decision, "needs_spec_change", "needs_spec_change takes highest priority")
    assert_eq(with_spec.spec_change_reason, "spec contradicts backward compatibility", "spec_change_reason backfilled from item reason")
  end)

  -- 6. Shape-preserving JSON archiving: [] for empty findings/items/state arrays, null for missing spec_change_reason
  test("review_contract: util.write_json archives empty arrays as [] and missing nullable fields as null", function()
    local tmp = H.tmpdir("wf-json-shape")

    -- Review with empty findings + literal "[]" and "null" strings untouched
    local rev_path = util.join_path(tmp, "review-1.json")
    local rev_obj = {
      verdict = "pass",
      summary = "All good; literal [] and null stay strings",
      test_coverage_ok = true,
      findings = {},
    }
    assert_true(util.write_json(rev_path, rev_obj, true, verify.REVIEW_JSON_SHAPE))
    local rev_raw = assert(util.read_file(rev_path))
    assert_true(rev_raw:find('"findings"%s*:%s*%[%]') ~= nil, "review findings archived as []: " .. rev_raw)
    assert_true(rev_raw:find("literal %[%] and null stay strings", 1, false) ~= nil, "ordinary string preserved")
    local rev_back = assert(util.read_json(rev_path))
    assert_eq(type(rev_back.findings), "table", "findings reads back as table")
    assert_eq(#rev_back.findings, 0, "findings reads back empty")
    assert_eq(type(rev_obj.findings), "table", "caller rev_obj not mutated")

    -- Triage with empty items and missing spec_change_reason
    local tri_path = util.join_path(tmp, "triage-1.json")
    local tri_obj = {
      decision = "pass",
      summary = "nothing to fix",
      items = {},
    }
    assert_true(util.write_json(tri_path, tri_obj, true, verify.TRIAGE_JSON_SHAPE))
    local tri_raw = assert(util.read_file(tri_path))
    assert_true(tri_raw:find('"items"%s*:%s*%[%]') ~= nil, "triage items archived as []: " .. tri_raw)
    assert_true(tri_raw:find('"spec_change_reason"%s*:%s*null') ~= nil, "missing spec_change_reason archived as null: " .. tri_raw)
    local tri_back = assert(util.read_json(tri_path))
    assert_eq(type(tri_back.items), "table", "items reads back as table")
    assert_eq(#tri_back.items, 0, "items reads back empty")
    assert_eq(tri_back.spec_change_reason, nil, "null spec_change_reason reads back as nil")
    assert_eq(tri_obj.spec_change_reason, nil, "caller tri_obj not mutated")

    -- Plan archiving: nested depends_on=[], complexity_reason=null, profile=null
    local plan_path = util.join_path(tmp, "02-plan.json")
    local plan_obj = {
      summary = "demo",
      tasks = {
        {
          id = "T1",
          title = "Task 1",
          description = "desc",
          complexity = "simple",
          depends_on = {},
          owns = { "a.lua" },
          test_points = { "ok" },
          accept_cmd = "test -f a.lua",
        },
      },
    }
    assert_true(util.write_json(plan_path, plan_obj, true, {
      arrays = { "tasks", "tasks.*.depends_on", "tasks.*.owns", "tasks.*.test_points" },
      nullable = { "tasks.*.complexity_reason", "tasks.*.profile" },
    }))
    local plan_raw = assert(util.read_file(plan_path))
    assert_true(plan_raw:find('"depends_on"%s*:%s*%[%]') ~= nil, "plan depends_on archived as []")
    assert_true(plan_raw:find('"complexity_reason"%s*:%s*null') ~= nil, "plan complexity_reason archived as null")
    assert_true(plan_raw:find('"profile"%s*:%s*null') ~= nil, "plan profile archived as null")

    -- state.save preserves empty arrays as [] while keeping empty maps as {}
    local rdir = util.join_path(tmp, "run")
    util.mkdir_p(rdir)
    local st = state.new_state{ project = "p", work = "w", origin_repo = "/r", clone_dir = "/c" }
    st.tasks.T1 = { id = "T1", status = "pending", depends_on = {}, lockfiles_changed = {}, waiting_options = {} }
    st.task_order = { "T1" }
    assert_true(state.save(rdir, st))
    local st_raw = assert(util.read_file(state.state_path(rdir)))
    assert_true(st_raw:find('"changes"%s*:%s*%[%]') ~= nil, "state.changes archived as []")
    assert_true(st_raw:find('"warnings"%s*:%s*%[%]') ~= nil, "state.warnings archived as []")
    assert_true(st_raw:find('"waiting_options"%s*:%s*%[%]') ~= nil, "state.waiting_options archived as []")
    assert_true(st_raw:find('"depends_on"%s*:%s*%[%]') ~= nil, "task.depends_on archived as []")
    assert_true(st_raw:find('"overrides"%s*:%s*%{%}') ~= nil, "state.overrides stays object {}")

    -- Regression F2: CR records store impact sublists under changes.*.impact.*, empty sublists must archive as []
    st.changes = {
      {
        id = "CR-001",
        path = "/c/docs/w/changes/CR-001.md",
        reason = "adjust scope",
        impact = {
          completed_affected = {},
          active_affected = { "T1" },
          pending_affected = {},
          downstream = {},
        },
        created_at = "2026-12-31T00:00:00Z",
      },
    }
    assert_true(state.save(rdir, st))
    local st_cr_raw = assert(util.read_file(state.state_path(rdir)))
    assert_true(st_cr_raw:find('"completed_affected"%s*:%s*%[%]') ~= nil, "CR impact.completed_affected archived as []: " .. st_cr_raw)
    assert_true(st_cr_raw:find('"pending_affected"%s*:%s*%[%]') ~= nil, "CR impact.pending_affected archived as []")
    assert_true(st_cr_raw:find('"downstream"%s*:%s*%[%]') ~= nil, "CR impact.downstream archived as []")
    local st_cr_back = assert(state.load(rdir))
    assert_eq(type(st_cr_back.changes[1].impact.completed_affected), "table", "CR impact.completed_affected reads back as table")
    assert_eq(#st_cr_back.changes[1].impact.completed_affected, 0, "CR impact.completed_affected reads back empty")
    assert_eq(st_cr_back.changes[1].impact.active_affected[1], "T1", "CR impact.active_affected preserves items")
  end)

  -- 7. Strict CLI terminal parsing across AGY, Claude, and Codex (success, error terminal, start-only),
  --    and summary phase never writes raw stream logs as 03-summary.md.
  test("review_contract: agent.parse_output enforces terminal states for agy/claude/codex and blocks raw log summary", function()
    local tmp = H.tmpdir("wf-cli-terminals")

    -- AGY: success, error terminal, start-only
    local agy_ok_log = table.concat({
      '{"event":"init","conversation_id":"agy-c1","init":{"model":"gemini-4-neon-high","cwd":"/repo"}}',
      '{"event":"step_update","step_update":{"state":"ACTIVE","step_type":"tool","tool_name":"read_file"}}',
      '{"event":"result","result":{"conversation_id":"agy-c1","status":"SUCCESS","response":"# AGY Summary\\nAll green."}}',
    }, "\n")
    local agy_err_log = table.concat({
      '{"event":"init","conversation_id":"agy-c2","init":{"model":"gemini-4-neon-high","cwd":"/repo"}}',
      '{"event":"result","result":{"conversation_id":"agy-c2","status":"ERROR","error":"upstream 503"}}',
    }, "\n")
    local agy_init_only_log = table.concat({
      '{"event":"init","conversation_id":"agy-c3","init":{"model":"gemini-4-neon-high","cwd":"/repo"}}',
      '{"event":"step_update","step_update":{"state":"ACTIVE","step_type":"tool","tool_name":"run_command"}}',
    }, "\n")

    local p_agy_ok = agent.parse_output("agy", agy_ok_log)
    assert_eq(p_agy_ok.ok, true, "agy success ok=true")
    assert_eq(p_agy_ok.error, nil, "agy success error=nil")
    assert_eq(p_agy_ok.session_id, "agy-c1", "agy success session_id")
    assert_eq(p_agy_ok.text, "# AGY Summary\nAll green.", "agy success text")

    local p_agy_err = agent.parse_output("agy", agy_err_log)
    assert_eq(p_agy_err.ok, false, "agy error terminal ok=false")
    assert_true((p_agy_err.error or ""):find("503", 1, true) ~= nil, "agy error message preserved")
    assert_eq(p_agy_err.text, nil, "agy error terminal must not backfill raw log")

    local p_agy_init = agent.parse_output("agy", agy_init_only_log)
    assert_eq(p_agy_init.ok, false, "agy start-only ok=false")
    assert_true(p_agy_init.error ~= nil, "agy start-only has error")
    assert_eq(p_agy_init.text, nil, "agy start-only must not backfill raw log")

    -- Claude: success, error terminal, start-only
    local claude_ok_log = table.concat({
      '{"type":"system","subtype":"init","session_id":"cl-1","cwd":"/repo"}',
      '{"type":"assistant","message":{"content":[{"type":"text","text":"Checking logs..."}]}}',
      '{"type":"result","subtype":"success","is_error":false,"session_id":"cl-1","result":"# Claude Summary\\nVerified."}',
    }, "\n")
    local claude_err_log = table.concat({
      '{"type":"system","subtype":"init","session_id":"cl-2","cwd":"/repo"}',
      '{"type":"result","subtype":"error_during_execution","is_error":true,"session_id":"cl-2","result":"API overloaded"}',
    }, "\n")
    local claude_init_only_log = table.concat({
      '{"type":"system","subtype":"init","session_id":"cl-3","cwd":"/repo"}',
      '{"type":"assistant","message":{"content":[{"type":"text","text":"Let me inspect the repository first."}]}}',
    }, "\n")

    local p_cl_ok = agent.parse_output("claude", claude_ok_log)
    assert_eq(p_cl_ok.ok, true, "claude success ok=true")
    assert_eq(p_cl_ok.error, nil, "claude success error=nil")
    assert_eq(p_cl_ok.session_id, "cl-1", "claude success session_id")
    assert_eq(p_cl_ok.text, "# Claude Summary\nVerified.", "claude success text")

    local p_cl_err = agent.parse_output("claude", claude_err_log)
    assert_eq(p_cl_err.ok, false, "claude error terminal ok=false")
    assert_true((p_cl_err.error or ""):find("overloaded", 1, true) ~= nil, "claude error message preserved")
    assert_eq(p_cl_err.text, nil, "claude error terminal must not backfill raw log")

    local p_cl_init = agent.parse_output("claude", claude_init_only_log)
    assert_eq(p_cl_init.ok, false, "claude start-only ok=false")
    assert_true(p_cl_init.error ~= nil, "claude start-only has error")
    assert_eq(p_cl_init.text, nil, "claude start-only must not use intro text or raw log")

    local claude_empty_result_log = table.concat({
      '{"type":"system","subtype":"init","session_id":"cl-4","cwd":"/repo"}',
      '{"type":"assistant","message":{"content":[{"type":"text","text":"# Claude Assistant Fallback"}]}}',
      '{"type":"result","subtype":"success","is_error":false,"session_id":"cl-4","result":""}',
    }, "\n")
    local p_cl_assist = agent.parse_output("claude", claude_empty_result_log)
    assert_eq(p_cl_assist.ok, true, "claude success with empty result ok=true")
    assert_eq(p_cl_assist.text, "# Claude Assistant Fallback", "claude recovers assistant text when result is empty")

    -- Codex: success (turn.completed + output_file), error terminal, start-only
    local codex_ok_log = table.concat({
      '{"type":"thread.started","thread_id":"cx-1"}',
      '{"type":"turn.started"}',
      '{"type":"item.completed","item":{"type":"agent_message","text":"# Codex Summary\\nComplete."}}',
      '{"type":"turn.completed","usage":{"input_tokens":10}}',
    }, "\n")
    local codex_err_log = table.concat({
      '{"type":"thread.started","thread_id":"cx-2"}',
      '{"type":"turn.started"}',
      '{"type":"turn.failed","error":{"message":"connection reset"}}',
    }, "\n")
    local codex_init_only_log = table.concat({
      '{"type":"thread.started","thread_id":"cx-3"}',
      '{"type":"turn.started"}',
    }, "\n")

    local p_cx_ok = agent.parse_output("codex", codex_ok_log)
    assert_eq(p_cx_ok.ok, true, "codex turn.completed ok=true")
    assert_eq(p_cx_ok.session_id, "cx-1", "codex session_id")
    assert_eq(p_cx_ok.text, "# Codex Summary\nComplete.", "codex text")

    local cx_out = util.join_path(tmp, "codex-out.txt")
    assert_true(util.write_file(cx_out, "# Codex Output File\nOK.\n"))
    local p_cx_file = agent.parse_output("codex", codex_init_only_log, cx_out)
    assert_eq(p_cx_file.ok, true, "codex non-empty output file ok=true")
    assert_eq(p_cx_file.text, "# Codex Output File\nOK.\n", "codex output file text")

    local p_cx_err = agent.parse_output("codex", codex_err_log)
    assert_eq(p_cx_err.ok, false, "codex turn.failed ok=false")
    assert_true((p_cx_err.error or ""):find("connection reset", 1, true) ~= nil, "codex error preserved")
    assert_eq(p_cx_err.text, nil, "codex error must not backfill raw log")

    local p_cx_init = agent.parse_output("codex", codex_init_only_log)
    assert_eq(p_cx_init.ok, false, "codex start-only ok=false")
    assert_true(p_cx_init.error ~= nil, "codex start-only has error")
    assert_eq(p_cx_init.text, nil, "codex start-only must not backfill raw log")

    local codex_recovered_log = table.concat({
      '{"type":"thread.started","thread_id":"cx-4"}',
      '{"type":"error","message":"Reconnecting... 1/5"}',
      '{"type":"item.completed","item":{"type":"agent_message","text":"Recovered"}}',
      '{"type":"turn.completed"}',
    }, "\n")
    local p_cx_rec = agent.parse_output("codex", codex_recovered_log)
    assert_eq(p_cx_rec.ok, true, "codex transient error before turn.completed succeeds")
    assert_eq(p_cx_rec.text, "Recovered", "codex recovered text")

    local codex_late_err_log = table.concat({
      '{"type":"thread.started","thread_id":"cx-5"}',
      '{"type":"turn.completed"}',
      '{"type":"error","message":"fatal post-turn error"}',
    }, "\n")
    local p_cx_late = agent.parse_output("codex", codex_late_err_log)
    assert_eq(p_cx_late.ok, false, "codex error after turn.completed fails")
    assert_eq(p_cx_late.text, nil, "codex late error does not backfill raw log")

    -- Summary stage integration: exit_code=0 with error or start-only stream MUST retry on attempt 1,
    -- stop at summary_failed gate on attempt 2, and NEVER write 03-summary.md!
    local bad_cases = {
      { name = "agy-err", tool = "agy", log = agy_err_log },
      { name = "agy-init", tool = "agy", log = agy_init_only_log },
      { name = "claude-err", tool = "claude", log = claude_err_log },
      { name = "claude-init", tool = "claude", log = claude_init_only_log },
      { name = "codex-err", tool = "codex", log = codex_err_log },
      { name = "codex-init", tool = "codex", log = codex_init_only_log },
    }
    for _, bc in ipairs(bad_cases) do
      local ctx = make_daemon_fixture(tmp, "sum-" .. bc.name)
      local spawned = stub_daemon_io()
      ctx.st.stage = "summary"
      ctx.st.tasks.T1.status = "done"

      local log_p = util.join_path(ctx.rdir, "logs", "summary-r1.log")
      local meta_p = util.join_path(ctx.rdir, "meta-summary-r1.json")
      assert_true(util.atomic_write(log_p, bc.log))
      assert_true(util.write_json(meta_p, { status = "done", exit_code = 0 }))

      -- Attempt 1 -> retries once, does not write summary
      ctx.st.active_runs["RUN:summary:1:100"] = {
        run_key = "RUN:summary:1:100",
        role = "summary",
        phase = "summary",
        round = 1,
        attempt = 1,
        profile_name = "claude_opus",
        tool = bc.tool,
        model = "test-model",
        meta_path = meta_p,
        log_path = log_p,
        cwd = ctx.clone_dir,
        prompt = "Generate summary",
        started_epoch = os.time(),
      }
      assert_true(state.save(ctx.rdir, ctx.st))
      daemon.reconcile_once(ctx)

      local sum_clone = util.join_path(ctx.clone_dir, ctx.st.docs_dir, "03-summary.md")
      local sum_cache = util.join_path(ctx.rdir, "03-summary.md")
      assert_eq(util.file_exists(sum_clone), false, bc.name .. " attempt 1 must not write clone 03-summary.md")
      assert_eq(util.file_exists(sum_cache), false, bc.name .. " attempt 1 must not write cache 03-summary.md")
      assert_eq(ctx.st.summary_path, nil, bc.name .. " attempt 1 summary_path stays nil")
      assert_eq(#spawned, 1, bc.name .. " attempt 1 spawned retry")

      -- Attempt 2 (use the actual retry run spawned by attempt 1) -> stops at error gate, still does not write summary
      local retry_rec = nil
      for _, rec in pairs(ctx.st.active_runs or {}) do
        retry_rec = rec
        break
      end
      assert_true(retry_rec ~= nil, bc.name .. " attempt 1 registered retry active_run")
      assert_eq(retry_rec.attempt, 2, bc.name .. " retry active_run has attempt=2")
      retry_rec.tool = bc.tool
      assert_true(util.atomic_write(retry_rec.log_path, bc.log))
      assert_true(util.write_json(retry_rec.meta_path, { status = "done", exit_code = 0 }))
      assert_true(state.save(ctx.rdir, ctx.st))
      daemon.reconcile_once(ctx)

      assert_eq(util.file_exists(sum_clone), false, bc.name .. " attempt 2 must not write clone 03-summary.md")
      assert_eq(util.file_exists(sum_cache), false, bc.name .. " attempt 2 must not write cache 03-summary.md")
      assert_eq(ctx.st.summary_path, nil, bc.name .. " attempt 2 summary_path stays nil")
      assert_eq(ctx.st.waiting_human, true, bc.name .. " attempt 2 enters waiting gate")
      assert_eq(ctx.st.waiting_kind, "summary_failed", bc.name .. " attempt 2 waiting_kind=summary_failed")
      assert_true(ctx.st.stage ~= "done", bc.name .. " attempt 2 must not mark done")
    end
  end)

  -- 8. Legacy plain-text fallback still works when raw log contains no stream events
  test("review_contract: plain-text and bare JSON fallback remains available when no stream events exist", function()
    local md = "# Acceptance Summary\n\nAll tasks passed.\n"
    local bare_review = '{"verdict":"pass","summary":"clean","test_coverage_ok":true,"findings":[]}'

    for _, tool in ipairs({ "agy", "claude", "codex" }) do
      local pm = agent.parse_output(tool, md)
      assert_eq(pm.ok, true, tool .. " plain markdown ok=true")
      assert_eq(pm.error, nil, tool .. " plain markdown error=nil")
      assert_eq(pm.text, md, tool .. " plain markdown text preserved")

      local pr = agent.parse_output(tool, bare_review)
      assert_eq(pr.ok, true, tool .. " bare review JSON ok=true")
      assert_true(type(pr.structured) == "table", tool .. " bare review structured decoded")
      local parsed_rev, rerr = verify.parse_review(pr.structured)
      assert_true(parsed_rev ~= nil, tool .. " bare review passes parse_review: " .. tostring(rerr))
    end

    -- Regression F3: plain-text Markdown containing example JSON code blocks (e.g. {"status":"done"},
    -- {"result":"ok"}, {"conversation_id":"ex","status":"ERROR"}, {"is_error":true}) must NOT be
    -- misinterpreted as CLI envelopes or overwrite Markdown body.
    local md_with_status = table.concat({
      "# Summary Report",
      "",
      "Example API payload:",
      "```json",
      '{"status":"done","note":"example"}',
      "```",
      "End of report.",
    }, "\n")
    local md_with_result = table.concat({
      "# Summary Report",
      "",
      "Example result snippet:",
      "```json",
      '{"result":"ok","session_id":"example-sid","conversation_id":"example-cid","status":"ERROR"}',
      "```",
      "All checks passed.",
    }, "\n")
    local md_with_is_error = table.concat({
      "# Summary Report",
      "",
      "```json",
      '{"is_error":true,"detail":"example doc"}',
      "```",
    }, "\n")

    for _, tool in ipairs({ "agy", "claude", "codex" }) do
      local p1 = agent.parse_output(tool, md_with_status, nil, "orig-sid")
      assert_eq(p1.ok, true, tool .. " markdown with status block ok=true")
      assert_eq(p1.error, nil, tool .. " markdown with status block error=nil")
      assert_eq(p1.text, md_with_status, tool .. " markdown with status block preserves full body")
      assert_eq(p1.session_id, "orig-sid", tool .. " markdown with status block preserves session_id")

      local p2 = agent.parse_output(tool, md_with_result, nil, "orig-sid")
      assert_eq(p2.ok, true, tool .. " markdown with result block ok=true")
      assert_eq(p2.error, nil, tool .. " markdown with result block error=nil")
      assert_eq(p2.text, md_with_result, tool .. " markdown with result block preserves full body")
      assert_eq(p2.session_id, "orig-sid", tool .. " markdown with result block does not hijack session_id")

      local p3 = agent.parse_output(tool, md_with_is_error, nil, "orig-sid")
      assert_eq(p3.ok, true, tool .. " markdown with is_error block ok=true")
      assert_eq(p3.text, md_with_is_error, tool .. " markdown with is_error block preserves full body")
    end

    -- Bare non-envelope JSON with status key must not fail AGY
    local p_bare_status = agent.parse_output("agy", '{"status":"done"}')
    assert_eq(p_bare_status.ok, true, "agy bare non-envelope status JSON ok=true")
    assert_eq(p_bare_status.text, '{"status":"done"}', "agy bare non-envelope status JSON text preserved")
    assert_true(type(p_bare_status.structured) == "table" and p_bare_status.structured.status == "done", "agy bare status structured decoded")

    -- Genuine single-object CLI envelopes still work for AGY and Claude
    local p_agy_single_ok = agent.parse_output("agy", '{"conversation_id":"agy-s1","status":"SUCCESS","response":"DONE"}')
    assert_eq(p_agy_single_ok.ok, true, "agy single-object SUCCESS envelope ok=true")
    assert_eq(p_agy_single_ok.session_id, "agy-s1", "agy single-object session_id")
    assert_eq(p_agy_single_ok.text, "DONE", "agy single-object response")

    local p_agy_single_err = agent.parse_output("agy", '{"conversation_id":"agy-s2","status":"ERROR","error":"upstream failed"}')
    assert_eq(p_agy_single_err.ok, false, "agy single-object ERROR envelope ok=false")
    assert_eq(p_agy_single_err.session_id, "agy-s2", "agy single-object error session_id")
    assert_true((p_agy_single_err.error or ""):find("upstream failed", 1, true) ~= nil, "agy single-object error message")
    assert_eq(p_agy_single_err.text, nil, "agy single-object error does not backfill raw log")

    local p_cl_single_ok = agent.parse_output("claude", '{"session_id":"cl-s1","result":"DONE"}')
    assert_eq(p_cl_single_ok.ok, true, "claude single-object envelope ok=true")
    assert_eq(p_cl_single_ok.session_id, "cl-s1", "claude single-object session_id")
    assert_eq(p_cl_single_ok.text, "DONE", "claude single-object result")

    local p_cl_single_err = agent.parse_output("claude", '{"session_id":"cl-s2","is_error":true,"result":"bad request"}')
    assert_eq(p_cl_single_err.ok, false, "claude single-object error envelope ok=false")
    assert_eq(p_cl_single_err.session_id, "cl-s2", "claude single-object error session_id")
    assert_true((p_cl_single_err.error or ""):find("bad request", 1, true) ~= nil, "claude single-object error message")
    assert_eq(p_cl_single_err.text, nil, "claude single-object error does not backfill raw log")
  end)
end
