-- Offline unit tests for `独立总审` (Arbiter) Task 2 (`review_arbiter`) & Round-4
-- `总审锁定核销模式 (Locked-Checklist Mode)` following `@poteto` Harness Engineering rules:
--   1) Schema & `verify.parse_review_arbiter` validation, deterministic decision recomputation,
--      zero-memory CLI isolation (`--no-session-persistence`), and unified `role=arbiter` override;
--   2) Round 3 review with 100% scope-creep findings delegates to `review_arbiter`, renders on
--      Progress Board (wide + 41-col mobile), and merges immediately on `pass` without Round 4;
--   3) `converge_rework` authorizes 1-time Round 4 Locked-Checklist Mode with `@poteto` external
--      behavior assertions, Deslop guardrails, narrow `git diff-tree` target-drift detection,
--      sealed scope-creep blacklist, dynamic `arbiter_takeover` vs `locked_checklist`, and Round 4 cap;
--   4) Strict zero-downgrade quota/error halt on `review_arbiter` and in-place `retry`/`fallback`.

return function(H)
  local util = require("util")
  local config = require("config")
  local state = require("state")
  local git = require("git")
  local agent = require("agent")
  local verify = require("verify")
  local daemon = require("daemon")
  local board = require("board")
  local handoff = require("handoff")
  local rexc = require("rex_compat")

  local test = H.test
  local assert_eq = H.assert_eq
  local assert_true = H.assert_true

  local function run_main_in_process(repo_root, args_tbl)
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

  local function make_fixture(tmp, label, cfg_opts)
    local cfg, info = H.make_cfg(tmp, { tag = label, overrides = cfg_opts })
    local iso_repo = H.make_repo_cfg(util.join_path(tmp, "iso-repo-" .. label), cfg)
    local origin = H.git_repo(util.join_path(tmp, "origin-" .. label), {
      files = {
        ["src/app.lua"] = "return 1\n",
        ["src/unrelated.lua"] = "return 'untouched'\n",
      },
    })
    local clone_dir = util.join_path(info.work_root, "proj-" .. label, "work-" .. label)
    local cloned = assert(git.clone_local(origin, clone_dir, "main", "aiw/work-" .. label))
    local wt_dir = util.normalize_path(clone_dir) .. ".worktrees/1"
    local wt = assert(git.ensure_worktree(clone_dir, wt_dir, "aiw/work-" .. label .. "-T1", "aiw/work-" .. label))

    local rdir = state.run_dir(cfg, "proj-" .. label, "work-" .. label)
    util.mkdir_p(rdir)
    local spec_path = util.join_path(rdir, "01-spec.md")
    assert_true(util.atomic_write(spec_path, "# Spec " .. label .. "\n\n## Out of Scope\n- Batch 3+ features\n"))

    local st = state.new_state{
      project = "proj-" .. label,
      work = "work-" .. label,
      origin_repo = origin,
      clone_dir = clone_dir,
      cloned = true,
      is_git = true,
      base_branch = "main",
      branch = "aiw/work-" .. label,
      docs_dir = "docs/work-" .. label,
      spec_path = spec_path,
      session_id = "fake-arbiter-sess-" .. label,
      discuss_block_id = "fake-discuss-blk-" .. label,
    }
    st.stage = "working"
    st.task_order = { "T1" }
    st.tasks = {
      T1 = {
        id = "T1",
        title = "Implement core state update",
        description = "Update src/app.lua cleanly",
        complexity = "complex",
        depends_on = {},
        owns = { "src/app.lua", "src/unrelated.lua" },
        test_points = { "returns expected value" },
        accept_cmd = "true",
        status = "working",
        round = 3,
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
      info = info,
      origin = origin,
      cloned = cloned,
      clone_dir = clone_dir,
      wt_dir = wt.worktree_dir,
      rdir = rdir,
      tdir = state.task_dir(rdir, "T1"),
      st = st,
    }
  end

  local function stub_daemon_io()
    local spawned = {}
    H.stub(rexc, "spawn_pane", function(opts)
      local id = #spawned + 1
      spawned[id] = opts
      return {
        block_id = "blk-arb-" .. tostring(id),
        window_id = "win-arb-" .. tostring(id),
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

  -- 1. Schema, deterministic decision recomputation, zero-memory CLI flags, and unified `role=arbiter` override
  test("arbiter: parse_review_arbiter enforces schema, @poteto behavior_assertion, zero-memory CLI, and unified arbiter override", function()
    local base_cfg = assert(config.load_models(H.REPO_ROOT))
    assert_true(base_cfg.roles.review_arbiter ~= nil, "review_arbiter role exists in models.toml")
    assert_eq(base_cfg.roles.review_arbiter.profile, "claude_fable", "review_arbiter default is claude_fable")
    assert_eq(base_cfg.roles.review_arbiter.fallback[1], "claude_opus", "review_arbiter backup #1 is claude_opus")
    assert_eq(base_cfg.roles.review_arbiter.fresh_session, true, "review_arbiter enforces fresh_session")

    local schema = assert(util.read_json(util.join_path(H.REPO_ROOT, "schemas", "review_arbiter.schema.json")))
    for k in pairs(schema.properties or {}) do
      assert_true(util.contains(schema.required or {}, k), "Codex schema rule: top-level key " .. k .. " must be in required")
    end
    for k in pairs(schema.properties.items.items.properties or {}) do
      assert_true(util.contains(schema.properties.items.items.required or {}, k), "Codex schema rule: item key " .. k .. " must be in required")
    end

    -- Zero-memory CLI enforcement on review_arbiter even when caller passes a session_id
    local argv, _, sid = agent.build_headless_cmd(base_cfg, base_cfg.profiles.claude_fable, "review_arbiter", {
      cwd = "/tmp/wt",
      add_dirs = { "/tmp/cache" },
      prompt = "arbitrate review",
      session_id = "shared-conductor-sid-MUST-NOT-LEAK",
    })
    assert_eq(sid, nil, "review_arbiter strips session_id")
    assert_true(util.contains(argv, "--no-session-persistence"), "claude review_arbiter passes --no-session-persistence")
    assert_eq(util.contains(argv, "--session-id"), false, "claude review_arbiter omits --session-id")

    local p_arb = agent.compose_prompt(base_cfg, "review_arbiter", "audit findings")
    local p_rev = agent.compose_prompt(base_cfg, "review", "locked review")
    assert_true(p_arb:find("Locked-Checklist Mode", 1, true) ~= nil, "review_arbiter prompt defines Locked-Checklist Mode")
    assert_true(p_arb:find("@poteto", 1, true) ~= nil, "review_arbiter prompt embeds @poteto guardrails")
    assert_true(p_rev:find("[LOCKED-CHECKLIST MODE]", 1, true) ~= nil, "review prompt defines LOCKED-CHECKLIST MODE")

    -- Deterministic decision recomputation & required @poteto fields
    local rev_data = H.sample_review({
      findings = {
        { id = "F1", severity = "major", location = "src/app.lua:10", issue = "real bug", suggestion = "fix it" },
        { id = "F2", severity = "major", location = "src/app.lua:20", issue = "batch 5 feature", suggestion = "add batch 5" },
      },
    })

    -- Missing behavior_assertion on must_fix is rejected
    local bad_missing_assert = {
      decision = "converge_rework",
      summary = "s",
      review_mode = "locked_checklist",
      review_mode_reason = "r",
      spec_change_reason = nil,
      ratchet_suggestion = nil,
      items = {
        { finding_id = "F1", classification = "must_fix", reason = "real", fix_instruction = "fix root cause", behavior_assertion = "", target_files = { "src/app.lua" } },
        { finding_id = "F2", classification = "scope_creep_reject", reason = "out of scope", fix_instruction = nil, behavior_assertion = nil, target_files = {} },
      },
    }
    local parsed_bad, berr = verify.parse_review_arbiter(bad_missing_assert, rev_data)
    assert_eq(parsed_bad, nil, "must_fix without behavior_assertion must be rejected")
    assert_true(tostring(berr):find("behavior_assertion", 1, true) ~= nil, "error mentions behavior_assertion")

    -- Model wrongly says "pass" despite 1 must_fix -> deterministically recomputed to "converge_rework"
    local wrong_pass = util.deepcopy(bad_missing_assert)
    wrong_pass.decision = "pass"
    wrong_pass.items[1].behavior_assertion = "Calling update() on concurrent write returns {ok=true} and preserves both keys"
    local p1 = assert(verify.parse_review_arbiter(wrong_pass, rev_data))
    assert_eq(p1.decision, "converge_rework", "must_fix forces decision=converge_rework")

    -- Model wrongly says "converge_rework" when 100% of items are scope_creep_reject -> recomputed to "pass"
    local all_creep = util.deepcopy(wrong_pass)
    all_creep.decision = "converge_rework"
    all_creep.items[1].classification = "scope_creep_reject"
    local p2 = assert(verify.parse_review_arbiter(all_creep, rev_data))
    assert_eq(p2.decision, "pass", "0 must_fix forces decision=pass")

    -- Unified `cmd=override role=arbiter` switches BOTH plan_review and review_arbiter
    local tmp = H.tmpdir("wf-arb-override")
    local fx = make_fixture(tmp, "arbov")
    run_main_in_process(fx.iso_repo, {
      cmd = "override",
      run_dir = fx.rdir,
      role = "arbiter",
      profile = "claude_opus",
      ensure_daemon = false,
      open_board = false,
    })
    local st_ov = assert(state.load(fx.rdir))
    assert_eq(st_ov.overrides.plan_review, "claude_opus", "arbiter override cascades to plan_review")
    assert_eq(st_ov.overrides.review_arbiter, "claude_opus", "arbiter override cascades to review_arbiter")
  end)

  -- 2. Round 3 review with 100% scope-creep findings delegates to review_arbiter, renders on board, and merges immediately
  test("arbiter: round 3 review with 100% scope-creep findings delegates to review_arbiter and merges directly without round 4", function()
    local tmp = H.tmpdir("wf-arb-direct-pass")
    local fx = make_fixture(tmp, "arbpass")
    local spawned = stub_daemon_io()

    assert_true(util.write_file(util.join_path(fx.wt_dir, "src/app.lua"), "return 100\n"))
    util.mkdir_p(fx.tdir)
    assert_true(util.atomic_write(util.join_path(fx.tdir, "result-3.md"), "# Round 3 result\nOutput: 100\n"))

    -- Step 1: handle_code_done at round 3 runs accept_cmd + dispatches review
    daemon.handle_code_done({ cfg = fx.cfg, st = fx.st, rdir = fx.rdir }, {
      task_id = "T1",
      role = "code_complex",
      phase = "code",
      round = 3,
      cwd = fx.wt_dir,
    })
    assert_eq(#spawned, 1, "spawned round 3 review")
    local rev_key, rev_rec = next(fx.st.active_runs)
    fx.st.active_runs[rev_key] = nil

    -- Step 2: Astra returns 2 out-of-scope major findings at round 3 -> MUST delegate to review_arbiter (NOT triage!)
    local rev3 = H.sample_review({
      findings = {
        { id = "R3-CREEP-1", severity = "major", location = "src/app.lua:1", issue = "Missing Batch 4 feature F038", suggestion = "Implement F038" },
        { id = "R3-CREEP-2", severity = "major", location = "src/app.lua:1", issue = "Hypothetical 1ns race outside spec", suggestion = "Rewrite lock" },
      },
    })
    daemon.handle_review_done({ cfg = fx.cfg, st = fx.st, rdir = fx.rdir }, rev_rec, {
      ok = true,
      structured = rev3,
      text = rex.json.encode(rev3),
    })
    assert_eq(#spawned, 2, "spawned review_arbiter instead of triage at round 3")
    assert_eq(fx.st.tasks.T1.status, "arbitrating", "task status is arbitrating")
    local arb_key, arb_rec = next(fx.st.active_runs)
    assert_eq(arb_rec.role, "review_arbiter", "dispatched role is review_arbiter")
    assert_eq(arb_rec.phase, "review_arbiter", "dispatched phase is review_arbiter")
    assert_eq(arb_rec.profile_name, "claude_fable", "uses claude_fable default")

    -- Verify Progress Board renders `● 独立总审` & `[■■■●]仲裁` at exact column widths (120-col & 41-col mobile)
    local wide_box = board.render_run_box(fx.cfg, fx.rdir, fx.st, {
      columns = 120,
      rows = 20,
      now_epoch = (arb_rec.started_epoch or os.time()) + 12,
      inspect_worktrees = false,
      inspect_artifacts = false,
    })
    local wide_txt = table.concat(wide_box, "\n")
    assert_true(wide_txt:find("● 独立总审", 1, true) ~= nil, "board shows ● 独立总审")
    assert_true(wide_txt:find("[■■■●]仲裁", 1, true) ~= nil, "board shows [■■■●]仲裁")
    for idx, line in ipairs(wide_box) do
      assert_eq(board.display_width(line), 120, "wide board row " .. idx .. " exact width=120")
    end
    local narrow_box = board.render_run_box(fx.cfg, fx.rdir, fx.st, {
      columns = 41,
      rows = 20,
      now_epoch = (arb_rec.started_epoch or os.time()) + 12,
      inspect_worktrees = false,
      inspect_artifacts = false,
    })
    for idx, line in ipairs(narrow_box) do
      assert_eq(board.display_width(line), 41, "narrow mobile row " .. idx .. " exact width=41")
    end

    -- Step 3: Arbiter seals both findings as scope_creep_reject -> merges T1 immediately without Round 4!
    fx.st.active_runs[arb_key] = nil
    local arb_out = {
      decision = "pass",
      summary = "两项均为超出 01-spec.md 的跨批次揽活与无触发前提假设，当前实现测试全绿，直接放行合回。",
      review_mode = "locked_checklist",
      review_mode_reason = "直接放行无需第 4 轮",
      spec_change_reason = nil,
      ratchet_suggestion = "grep -q 'return 100' src/app.lua",
      items = {
        { finding_id = "R3-CREEP-1", classification = "scope_creep_reject", reason = "属于 Out of Scope 后续批次", fix_instruction = nil, behavior_assertion = nil, target_files = {} },
        { finding_id = "R3-CREEP-2", classification = "scope_creep_reject", reason = "无现实触发路径", fix_instruction = nil, behavior_assertion = nil, target_files = {} },
      },
    }
    daemon.handle_review_arbiter_done({ cfg = fx.cfg, st = fx.st, rdir = fx.rdir }, arb_rec, {
      ok = true,
      structured = arb_out,
      text = rex.json.encode(arb_out),
    })

    assert_eq(#spawned, 2, "zero Round 4 coding spawned when Arbiter rules pass")
    assert_eq(fx.st.tasks.T1.status, "done", "T1 merged cleanly to done")
    assert_eq(fx.st.tasks.T1.round, 3, "T1 finished at round 3")
    assert_eq(#(fx.st.tasks.T1.rejected_findings or {}), 2, "2 sealed scope-creep findings recorded for 03-summary.md")
    assert_true(util.file_exists(util.join_path(fx.tdir, "arbiter-3.md")), "arbiter-3.md report archived")
  end)

  -- 3. converge_rework reshapes Round 4 into Locked-Checklist Mode (@poteto rules, narrow diff-tree drift & arbiter_takeover)
  test("arbiter: converge_rework reshapes Round 4 into Locked-Checklist Mode with @poteto assertions and arbiter_takeover", function()
    local tmp = H.tmpdir("wf-arb-converge")
    local fx = make_fixture(tmp, "arbconv")
    local spawned = stub_daemon_io()

    assert_true(util.write_file(util.join_path(fx.wt_dir, "src/app.lua"), "return 0 -- bug: off by one\n"))
    util.mkdir_p(fx.tdir)
    assert_true(util.atomic_write(util.join_path(fx.tdir, "result-3.md"), "# R3\n"))

    daemon.handle_code_done({ cfg = fx.cfg, st = fx.st, rdir = fx.rdir }, {
      task_id = "T1",
      role = "code_complex",
      phase = "code",
      round = 3,
      cwd = fx.wt_dir,
    })
    local rev_key, rev_rec = next(fx.st.active_runs)
    fx.st.active_runs[rev_key] = nil

    local rev3 = H.sample_review({
      findings = {
        { id = "R3-REAL-1", severity = "major", location = "src/app.lua:1", issue = "Returns 0 instead of 1 per spec", suggestion = "Return 1" },
        { id = "R3-CREEP-9", severity = "major", location = "src/unrelated.lua:1", issue = "Out-of-scope style nit inflated to major", suggestion = "Refactor unrelated.lua" },
      },
    })
    daemon.handle_review_done({ cfg = fx.cfg, st = fx.st, rdir = fx.rdir }, rev_rec, {
      ok = true,
      structured = rev3,
      text = rex.json.encode(rev3),
    })
    local arb_key, arb_rec = next(fx.st.active_runs)
    fx.st.active_runs[arb_key] = nil

    -- Arbiter keeps ONLY R3-REAL-1, seals R3-CREEP-9, and selects `arbiter_takeover` (Option 3 Way 2!)
    local arb_out = {
      decision = "converge_rework",
      summary = "R3-REAL-1 确属返回值错误需修；R3-CREEP-9 属越界虚标 major 予以封存，第 4 次复审由独立总审直接接管核销。",
      review_mode = "arbiter_takeover",
      review_mode_reason = "原审查员将非目标文件风格问题虚标为 major，第 4 轮由总审模型零记忆闭环核销",
      spec_change_reason = nil,
      ratchet_suggestion = "lua -e 'assert(dofile(\"src/app.lua\") == 1)'",
      items = {
        {
          finding_id = "R3-REAL-1",
          classification = "must_fix",
          reason = "返回值违背冻结规格",
          fix_instruction = "将 src/app.lua 返回值修正为 1，严禁特判或吞错",
          behavior_assertion = "先红后绿验证 require('src.app') 返回 1，并在 result-4.md 附上真实运行输出",
          target_files = { "src/app.lua" },
        },
        {
          finding_id = "R3-CREEP-9",
          classification = "scope_creep_reject",
          reason = "无关文件虚标严重度，永久封存",
          fix_instruction = nil,
          behavior_assertion = nil,
          target_files = {},
        },
      },
    }
    daemon.handle_review_arbiter_done({ cfg = fx.cfg, st = fx.st, rdir = fx.rdir }, arb_rec, {
      ok = true,
      structured = arb_out,
      text = rex.json.encode(arb_out),
    })

    -- Verify Round 4 coding was dispatched with Locked-Checklist brief & @poteto rules
    assert_eq(fx.st.tasks.T1.round, 4, "advanced into Round 4 convergence round")
    assert_eq(fx.st.tasks.T1.max_rounds_override, 4, "max_rounds extended by exactly 1 round to 4")
    assert_eq(fx.st.tasks.T1.status, "working", "Round 4 coding active")
    local brief4 = assert(util.read_file(util.join_path(fx.tdir, "task.md")))
    assert_true(brief4:find("总审锁定核销模式", 1, true) ~= nil, "task.md contains Locked-Checklist header")
    assert_true(brief4:find("Prove It Works", 1, true) ~= nil, "task.md enforces Prove It Works physical evidence")
    assert_true(brief4:find("Deslop", 1, true) ~= nil, "task.md enforces Deslop iron rules")
    assert_true(brief4:find("R3-REAL-1", 1, true) ~= nil, "task.md includes approved fix R3-REAL-1")

    -- Finish Round 4 coding (touching both src/app.lua and src/unrelated.lua to verify narrow delta-tree drift detection!)
    local code4_key, code4_rec = next(fx.st.active_runs)
    fx.st.active_runs[code4_key] = nil
    assert_true(util.write_file(util.join_path(fx.wt_dir, "src/app.lua"), "return 1\n"))
    assert_true(util.write_file(util.join_path(fx.wt_dir, "src/unrelated.lua"), "return 'drifted-in-r4'\n"))
    assert_true(util.atomic_write(util.join_path(fx.tdir, "result-4.md"), "# Round 4 Result\nProve It Works output: 1\n"))

    daemon.handle_code_done({ cfg = fx.cfg, st = fx.st, rdir = fx.rdir }, code4_rec)

    -- Assert narrow delta files & target drift were deterministically computed via git diff-tree,
    -- AND Round 4 review was switched to `claude_fable` (`arbiter_takeover`) with `[LOCKED-CHECKLIST MODE]` prompt!
    assert_eq(table.concat(fx.st.tasks.T1.locked_target_drift or {}, ","), "src/unrelated.lua", "narrow diff-tree caught modification outside target_files")
    local rev4_key, rev4_rec = next(fx.st.active_runs)
    assert_true(rev4_rec ~= nil and rev4_rec.phase == "review", "Round 4 review spawned")
    assert_eq(rev4_rec.profile_name, "claude_fable", "arbiter_takeover routed Round 4 review to claude_fable instead of codex_astra")
    assert_true((rev4_rec.prompt or ""):find("[LOCKED-CHECKLIST MODE", 1, true) ~= nil, "Round 4 review prompt switched to LOCKED-CHECKLIST MODE")
    assert_true((rev4_rec.prompt or ""):find("R3-CREEP-9", 1, true) ~= nil, "Round 4 review prompt injects Sealed Scope-Creep Blacklist")

    -- If Round 4 closed-loop review STILL fails -> halts at max_rounds (4) instead of spiraling into Round 5!
    fx.st.active_runs[rev4_key] = nil
    local rev4_fail = H.sample_review({
      findings = {
        { id = "R4-SLOP-1", severity = "major", location = "src/unrelated.lua:1", issue = "Unapproved edit outside target_files", suggestion = "Revert unrelated.lua" },
      },
    })
    daemon.handle_review_done({ cfg = fx.cfg, st = fx.st, rdir = fx.rdir }, rev4_rec, {
      ok = true,
      structured = rev4_fail,
      text = rex.json.encode(rev4_fail),
    })
    local tri4_key, tri4_rec = next(fx.st.active_runs)
    assert_eq(tri4_rec.phase, "triage", "arbiter only intervenes once; Round 4 findings route to final triage")
    fx.st.active_runs[tri4_key] = nil
    local tri4_rework = {
      decision = "rework",
      summary = "revert unrelated.lua",
      spec_change_reason = nil,
      items = {
        { finding_id = "R4-SLOP-1", action = "fix", reason = "revert unapproved target drift" },
      },
    }
    daemon.handle_triage_done({ cfg = fx.cfg, st = fx.st, rdir = fx.rdir }, tri4_rec, {
      ok = true,
      structured = tri4_rework,
      text = rex.json.encode(tri4_rework),
    })
    assert_eq(fx.st.waiting_human, true, "halts at gate after Round 4 convergence limit")
    assert_eq(fx.st.waiting_kind, "max_rounds", "halts at max_rounds (4), zero infinite Round 5 spiral")
    assert_eq(fx.st.tasks.T1.round, 4, "capped at round 4")
  end)

  -- 4. Quota or crash on review_arbiter halts without auto-downgrade and retry/fallback resumes review_arbiter in-place
  test("arbiter: quota or crash on review_arbiter halts without downgrade and retry/fallback resumes in-place", function()
    local tmp = H.tmpdir("wf-arb-quota")
    local fx = make_fixture(tmp, "arbquota")
    local spawned = stub_daemon_io()

    assert_true(util.write_file(util.join_path(fx.wt_dir, "src/app.lua"), "return 1\n"))
    util.mkdir_p(fx.tdir)
    assert_true(util.atomic_write(util.join_path(fx.tdir, "result-3.md"), "# R3\n"))

    daemon.handle_code_done({ cfg = fx.cfg, st = fx.st, rdir = fx.rdir }, {
      task_id = "T1",
      role = "code_complex",
      phase = "code",
      round = 3,
      cwd = fx.wt_dir,
    })
    local rev_key, rev_rec = next(fx.st.active_runs)
    fx.st.active_runs[rev_key] = nil
    local rev3 = H.sample_review()
    daemon.handle_review_done({ cfg = fx.cfg, st = fx.st, rdir = fx.rdir }, rev_rec, {
      ok = true,
      structured = rev3,
      text = rex.json.encode(rev3),
    })

    local arb_key, arb_rec = next(fx.st.active_runs)
    assert_eq(arb_rec.phase, "review_arbiter", "review_arbiter active")
    util.mkdir_p(util.dirname(arb_rec.log_path))
    assert_true(util.atomic_write(arb_rec.log_path, "Error: usage limit reached on claude-fable-5-2. Try again at 18:00.\n"))
    daemon.handle_run_finished({ cfg = fx.cfg, st = fx.st, rdir = fx.rdir }, arb_key, {
      status = "error",
      exit_code = 1,
    })

    assert_eq(fx.st.waiting_human, true, "review_arbiter quota halts immediately without auto-downgrade")
    assert_eq(fx.st.waiting_kind, "quota", "waiting_kind is quota")
    assert_eq(fx.st.tasks.T1.waiting_phase, "review_arbiter", "waiting_phase is review_arbiter")
    assert_eq(fx.st.tasks.T1.waiting_role, "review_arbiter", "waiting_role is review_arbiter")

    -- Human approves fallback to `claude_opus` (`xhigh`) -> resumes `review_arbiter` directly in-place without re-coding!
    local before_fb = #spawned
    run_main_in_process(fx.iso_repo, {
      cmd = "resolve",
      run_dir = fx.rdir,
      action = "fallback",
      profile = "claude_opus",
      task_id = "T1",
    })
    daemon.reconcile_once({ cfg = fx.cfg, st = fx.st, rdir = fx.rdir })
    assert_eq(#spawned, before_fb + 1, "spawned replacement review_arbiter directly")
    local _, resumed_arb = next(fx.st.active_runs)
    assert_eq(resumed_arb.phase, "review_arbiter", "resumed directly into review_arbiter")
    assert_eq(resumed_arb.profile_name, "claude_opus", "switched review_arbiter to claude_opus")
    assert_eq(fx.st.tasks.T1.round, 3, "round preserved at 3")
  end)
end
