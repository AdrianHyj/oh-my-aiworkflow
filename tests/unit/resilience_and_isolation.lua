-- Offline regression tests for:
--   1) Zero live Rex workspace creation in offline `cmd = "resolve"` runs (`auto_prompt_on_complete = false`);
--   2) In-place `triage` retry & fallback on `error`/`quota` gates without re-coding or wasting rounds;
--   3) Stepped non-blocking backoff self-healing (3s -> 8s -> 15s) on 0-token startup network blips
--      (e.g. AGY `loadCodeAssist: EOF`) without burning rounds, invocations, or idle `busy_seconds`.

return function(H)
  local util = require("util")
  local state = require("state")
  local git = require("git")
  local agent = require("agent")
  local verify = require("verify")
  local daemon = require("daemon")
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
        ["src/app.lua"] = "return 42\n",
      },
    })
    local clone_dir = util.join_path(info.work_root, "proj-" .. label, "work-" .. label)
    local cloned = assert(git.clone_local(origin, clone_dir, "main", "aiw/work-" .. label))
    local wt_dir = util.normalize_path(clone_dir) .. ".worktrees/1"
    local wt = assert(git.ensure_worktree(clone_dir, wt_dir, "aiw/work-" .. label .. "-T1", "aiw/work-" .. label))

    local rdir = state.run_dir(cfg, "proj-" .. label, "work-" .. label)
    util.mkdir_p(rdir)
    local spec_path = util.join_path(rdir, "01-spec.md")
    assert_true(util.atomic_write(spec_path, "# Spec " .. label .. "\n"))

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
      session_id = "fake-offline-sess-" .. label,
      discuss_block_id = "fake-discuss-blk-" .. label,
    }
    st.stage = "working"
    st.task_order = { "T1" }
    st.tasks = {
      T1 = {
        id = "T1",
        title = "Task 1",
        description = "Update src/app.lua",
        complexity = "simple",
        depends_on = {},
        owns = { "src/app.lua" },
        test_points = { "returns value" },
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

  -- 1. Offline cmd="resolve" must NEVER call rexc.create_session even when st.session_id is fake
  test("isolation: cmd=resolve in offline mode never calls rexc.create_session or leaks live Rex workspaces", function()
    local tmp = H.tmpdir("wf-resolve-no-leak")
    local fx = make_fixture(tmp, "noleak")
    local create_calls = 0
    H.stub(rexc, "create_session", function(label)
      create_calls = create_calls + 1
      error("rexc.create_session must NOT be called in offline unit test: " .. tostring(label), 2)
    end)

    state.set_waiting(fx.st, "error", "synthetic error", { "retry", "fallback", "skip", "abort" }, "T1")
    fx.st.tasks.T1.status = "waiting"
    assert_true(state.save(fx.rdir, fx.st))

    run_main_in_process(fx.iso_repo, { cmd = "resolve", run_dir = fx.rdir, action = "retry", task_id = "T1" })
    assert_eq(create_calls, 0, "offline resolve action=retry must never create a Rex session")

    local reloaded = assert(state.load(fx.rdir))
    assert_eq(reloaded.session_id, "fake-offline-sess-noleak", "fake session_id untouched in offline mode")

    state.set_waiting(reloaded, "quota", "synthetic quota", { "fallback", "retry", "abort" }, "T1")
    reloaded.tasks.T1.status = "waiting"
    assert_true(state.save(fx.rdir, reloaded))
    run_main_in_process(fx.iso_repo, {
      cmd = "resolve",
      run_dir = fx.rdir,
      action = "fallback",
      profile = "claude_opus",
      task_id = "T1",
    })
    assert_eq(create_calls, 0, "offline resolve action=fallback must never create a Rex session")
  end)

  -- 2. Non-network triage crash records waiting_phase="triage"; retry & fallback resume triage in-place without re-coding
  test("resilience: triage error gate records waiting_phase and retry/fallback resumes triage in-place without re-coding", function()
    local tmp = H.tmpdir("wf-triage-inplace")
    local fx = make_fixture(tmp, "triinplace")
    local spawned = stub_daemon_io()

    -- Complete T1 round 1 edit + review artifact on disk
    assert_true(util.write_file(util.join_path(fx.wt_dir, "src/app.lua"), "return 99\n"))
    util.mkdir_p(fx.tdir)
    assert_true(util.atomic_write(util.join_path(fx.tdir, "result-1.md"), "# Result 1\n"))
    daemon.handle_code_done({ cfg = fx.cfg, st = fx.st, rdir = fx.rdir }, {
      task_id = "T1",
      role = "code_simple",
      phase = "code",
      round = 1,
      cwd = fx.wt_dir,
    })
    assert_eq(#spawned, 1, "spawned review")
    assert_eq(fx.st.tasks.T1.status, "reviewing", "status reviewing")

    -- Finish review with 1 minor finding -> dispatches triage attempt 1
    local rev_rkey, rev_rec = next(fx.st.active_runs)
    fx.st.active_runs[rev_rkey] = nil
    local rev_payload = H.sample_review({
      verdict = "pass",
      findings = {
        { id = "T1-M1", severity = "minor", location = "src/app.lua:1", issue = "minor wording", suggestion = "optional" },
      },
    })
    daemon.handle_review_done({ cfg = fx.cfg, st = fx.st, rdir = fx.rdir }, rev_rec, {
      ok = true,
      structured = rev_payload,
      text = rex.json.encode(rev_payload),
    })
    assert_eq(#spawned, 2, "spawned triage attempt 1")
    assert_eq(fx.st.tasks.T1.status, "triaging", "status triaging")

    -- Simulate 2 non-network crashes on triage -> stops at error gate with waiting_phase="triage"
    for attempt = 1, 2 do
      local tri_key, tri_rec = next(fx.st.active_runs)
      assert_true(tri_rec ~= nil and tri_rec.phase == "triage", "active triage attempt " .. tostring(attempt))
      util.mkdir_p(util.dirname(tri_rec.log_path))
      assert_true(util.atomic_write(tri_rec.log_path, "fatal: internal CLI panic (non-network)\n"))
      daemon.handle_run_finished({ cfg = fx.cfg, st = fx.st, rdir = fx.rdir }, tri_key, {
        status = "error",
        exit_code = 1,
      })
    end

    assert_eq(fx.st.waiting_human, true, "triage crash stops at error gate after 2 attempts")
    assert_eq(fx.st.waiting_kind, "error", "waiting_kind is error")
    assert_eq(fx.st.tasks.T1.waiting_phase, "triage", "waiting_phase recorded as triage")
    assert_eq(fx.st.tasks.T1.waiting_role, "triage", "waiting_role recorded as triage")
    assert_eq(fx.st.tasks.T1.round, 1, "round preserved at 1")

    -- Run `wf resolve action=retry` -> next reconcile_once must spawn ONLY triage (NOT code_simple or review!)
    local spawned_before_retry = #spawned
    run_main_in_process(fx.iso_repo, { cmd = "resolve", run_dir = fx.rdir, action = "retry", task_id = "T1" })
    daemon.reconcile_once({ cfg = fx.cfg, st = fx.st, rdir = fx.rdir })

    assert_eq(#spawned, spawned_before_retry + 1, "exactly one run spawned after triage retry")
    local _, resumed_rec = next(fx.st.active_runs)
    assert_true(resumed_rec ~= nil, "active run present")
    assert_eq(resumed_rec.phase, "triage", "resumed directly into triage without re-coding or re-reviewing")
    assert_eq(fx.st.tasks.T1.round, 1, "coding round not decremented or burned")

    -- Test `action=fallback` on triage error gate as well -> switches st.overrides.triage and resumes triage in-place
    for attempt = 1, 2 do
      local tri_key, tri_rec = next(fx.st.active_runs)
      util.mkdir_p(util.dirname(tri_rec.log_path))
      assert_true(util.atomic_write(tri_rec.log_path, "fatal: internal CLI panic (non-network)\n"))
      daemon.handle_run_finished({ cfg = fx.cfg, st = fx.st, rdir = fx.rdir }, tri_key, {
        status = "error",
        exit_code = 1,
      })
    end
    assert_eq(fx.st.tasks.T1.waiting_phase, "triage", "waiting_phase recorded again")
    local spawned_before_fb = #spawned
    run_main_in_process(fx.iso_repo, {
      cmd = "resolve",
      run_dir = fx.rdir,
      action = "fallback",
      profile = "claude_opus",
      task_id = "T1",
    })
    daemon.reconcile_once({ cfg = fx.cfg, st = fx.st, rdir = fx.rdir })
    assert_eq(#spawned, spawned_before_fb + 1, "fallback spawned triage directly")
    local _, fb_rec = next(fx.st.active_runs)
    assert_eq(fb_rec.phase, "triage", "fallback resumed triage directly")
    assert_eq(fb_rec.profile_name, "claude_opus", "triage switched to claude_opus")
  end)

  -- 3. 0-token startup network blip (AGY loadCodeAssist: EOF) backs off across stepped tiers (default 15..480s)
  --    and even when exhausting all tiers halts at error gate without burning rounds, invocations, thrashing, or busy_seconds
  test("resilience: 0-token startup network blip (loadCodeAssist: EOF) backs off across stepped tiers without burning rounds, invocations, or busy_seconds", function()
    local agy_eof_log = table.concat({
      'error: Eligibility check failed: Post "https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist": EOF',
      '{"event":"result","result":{"conversation_id":"","status":"ERROR","response":"","error":"Eligibility check failed: Post \\"https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist\\": EOF","duration_seconds":0.12,"num_turns":0,"usage":{"total_tokens":0},"finished_reason":"error"}}',
    }, "\n")
    local hit, pat = agent.check_transient_network_error("agy", agy_eof_log)
    assert_eq(hit, true, "detects AGY loadCodeAssist EOF startup blip")
    assert_eq(pat, "loadcodeassist", "matched loadcodeassist")

    -- Mid-turn failure AFTER a tool step MUST NOT be treated as a 0-token startup blip
    local mid_turn_log = table.concat({
      '{"event":"step_update","step_update":{"state":"ACTIVE","step_type":"tool","tool_name":"edit_file"}}',
      'error: Post "https://daily-cloudcode-pa.googleapis.com/v1internal:stream": EOF',
    }, "\n")
    assert_eq((agent.check_transient_network_error("agy", mid_turn_log)), false, "mid-turn error after tool execution is not 0-token startup blip")

    -- Verify default models.toml configures the full 7-tier backoff schedule "15,30,45,60,120,240,480"
    local config = require("config")
    local def_cfg = assert(config.load_models(H.REPO_ROOT))
    assert_eq(def_cfg.settings.transient_network_backoff_seconds, "15,30,45,60,120,240,480", "default 7-tier backoff schedule in models.toml")

    local tmp = H.tmpdir("wf-net-backoff")
    local fx = make_fixture(tmp, "netbackoff", {
      transient_network_backoff_seconds = "15,30",
      max_total_invocations = 5,
    })
    local spawned = stub_daemon_io()
    local now_t = 1000
    local ctx = {
      cfg = fx.cfg,
      st = fx.st,
      rdir = fx.rdir,
      now = function() return now_t end,
    }

    -- Put T1 into pending so reconcile_once dispatches round 1 coding at t=1000
    fx.st.tasks.T1.status = "pending"
    fx.st.tasks.T1.round = 0
    assert_true(state.save(fx.rdir, fx.st))

    daemon.reconcile_once(ctx)
    assert_eq(#spawned, 1, "initial code dispatch at t=1000")
    assert_eq(ctx.st.tasks.T1.round, 1, "round=1")
    assert_eq(ctx.st.total_invocations, 1, "invocations=1")

    -- At t=1000, CLI immediately exits 1 with 0-token loadCodeAssist: EOF -> tier 1 (15s)
    local _, rec1 = next(ctx.st.active_runs)
    util.mkdir_p(util.dirname(rec1.log_path))
    assert_true(util.atomic_write(rec1.log_path, agy_eof_log))
    assert_true(util.write_json(rec1.meta_path, { status = "error", exit_code = 1, started_at = 1000, ended_at = 1000 }, true))

    daemon.reconcile_once(ctx)
    assert_eq(#spawned, 1, "must NOT retry at 0ms during 15s backoff window")
    assert_eq(ctx.st.waiting_human, false, "must NOT drop into error or stalled gate during backoff")
    assert_eq(ctx.st.total_invocations, 0, "0-token startup failure refunded from invocation budget")
    assert_eq(ctx.st.tasks.T1.round, 1, "coding round preserved at 1")

    -- At t=1014 (still 1s before 15s backoff expires): nothing spawned, 0 busy_seconds, no stalled gate
    now_t = 1014
    daemon.reconcile_once(ctx)
    assert_eq(#spawned, 1, "still waiting out 15s backoff at t=1014")
    assert_eq(ctx.st.waiting_human, false, "watchdog respects pending backoff at t=1014")
    assert_eq(tonumber(ctx.st.busy_seconds) or 0, 0, "idle backoff wait does not inflate busy_seconds")

    -- At t=1015 (15s elapsed): backoff retry 1/2 fires automatically at same round=1!
    now_t = 1015
    daemon.reconcile_once(ctx)
    assert_eq(#spawned, 2, "backoff retry 1/2 dispatched at t=1015")
    assert_eq(ctx.st.tasks.T1.round, 1, "still round 1 on backoff retry")
    assert_eq(ctx.st.total_invocations, 1, "invocations=1 on live retry")

    -- Second EOF at t=1015 -> schedules tier 2 (30s -> retry 2/2 at t=1045)
    local _, rec2 = next(ctx.st.active_runs)
    assert_eq(rec2.net_retry, 1, "net_retry=1 tracked on run_rec")
    util.mkdir_p(util.dirname(rec2.log_path))
    assert_true(util.atomic_write(rec2.log_path, agy_eof_log))
    assert_true(util.write_json(rec2.meta_path, { status = "error", exit_code = 1, started_at = 1015, ended_at = 1015 }, true))

    daemon.reconcile_once(ctx)
    assert_eq(#spawned, 2, "waiting 30s before retry 2/2")
    now_t = 1044
    daemon.reconcile_once(ctx)
    assert_eq(#spawned, 2, "not yet due at t=1044")
    now_t = 1045
    daemon.reconcile_once(ctx)
    assert_eq(#spawned, 3, "backoff retry 2/2 dispatched at t=1045")
    local _, rec3 = next(ctx.st.active_runs)
    assert_eq(rec3.net_retry, 2, "net_retry=2 tracked on run_rec")
    assert_eq(ctx.st.tasks.T1.round, 1, "coding round still 1 after 2 startup blips")
    assert_eq(ctx.st.total_invocations, 1, "only 1 net invocation counted")

    -- Third EOF at t=1045 exhausts all backoff tiers:
    -- MUST halt at `error` gate (NEVER burn round 1->2, NEVER trip thrashing or max_rounds, refund invocation),
    -- and `action=retry` must resume at the EXACT SAME round=1!
    util.mkdir_p(util.dirname(rec3.log_path))
    assert_true(util.atomic_write(rec3.log_path, agy_eof_log))
    assert_true(util.write_json(rec3.meta_path, { status = "error", exit_code = 1, started_at = 1045, ended_at = 1045 }, true))
    daemon.reconcile_once(ctx)

    assert_eq(ctx.st.waiting_human, true, "exhausted backoff halts cleanly")
    assert_eq(ctx.st.waiting_kind, "error", "halts at error gate, NOT thrashing or max_rounds")
    assert_eq(ctx.st.tasks.T1.round, 1, "round preserved at 1 even after exhausting backoff")
    assert_eq(ctx.st.total_invocations, 0, "final 0-token attempt also refunded")
    assert_eq(#(ctx.st.tasks.T1.error_signatures or {}), 0, "0-token network blip never pollutes thrashing error_signatures")

    run_main_in_process(fx.iso_repo, { cmd = "resolve", run_dir = fx.rdir, action = "retry", task_id = "T1" })
    now_t = 1050
    daemon.reconcile_once(ctx)
    assert_eq(#spawned, 4, "manual retry after network recovery dispatches coding")
    assert_eq(ctx.st.tasks.T1.round, 1, "resumed coding is STILL round 1 (zero rounds lost to network outage)")
  end)
end
