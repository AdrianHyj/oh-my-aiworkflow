-- Offline unit tests for T5 Delivery Gate (F008, F009, F018, F080, F063).
-- Covers shared lua/delivery.lua checks, acceptance_failed / summary_failed /
-- partial_delivery / nothing_delivered gates, approved_tasks pre-clone validation,
-- wf push-back refusal & origin repo invariants, post-acceptance non-docs commit
-- rejection, switch decoupling, board done/skipped display, and daemon restart idempotence.

return function(H)
  local util = require("util")
  local config = require("config")
  local state = require("state")
  local dag = require("dag")
  local git = require("git")
  local verify = require("verify")
  local daemon = require("daemon")
  local delivery = require("delivery")
  local handoff = require("handoff")
  local board = require("board")
  local rexc = require("rex_compat")

  local test = H.test
  local assert_eq = H.assert_eq
  local assert_true = H.assert_true
  local assert_error = H.assert_error

  local orig_rex_exec_start = rex and type(rex.exec) == "table" and rawget(rex.exec, "start") or nil

  -- Offline test isolation guard (T5-R3-01): fail immediately if any test triggers an unstubbed
  -- detached `rex.exec.start` (e.g. wf_gate_alert / wf_acceptance_prompt / Discuss notification).
  local function guard_rex_exec_start()
    if rex and type(rex.exec) == "table" and rawget(rex.exec, "start") == orig_rex_exec_start then
      H.stub(rex.exec, "start", function(argv)
        local cmd = type(argv) == "table" and table.concat(argv, " ") or tostring(argv)
        error("unexpected real rex.exec.start in offline unit test: " .. cmd, 2)
      end)
    end
  end

  local function run_main_in_process(repo_dir, args_tbl)
    local merged_args = util.deepcopy(args_tbl or {})
    merged_args.repo_root = merged_args.repo_root or repo_dir
    local prev_args = rex.args
    rex.args = merged_args
    local chunk, lerr = loadfile(util.join_path(repo_dir, "lua", "main.lua"))
    if not chunk then
      rex.args = prev_args
      return false, nil, tostring(lerr)
    end
    local ok, res = pcall(chunk)
    rex.args = prev_args
    if not ok then
      return false, nil, tostring(res)
    end
    return true, res, ""
  end

  local function run_main_cmd(repo_dir, args_tbl)
    local r = rex.exec({
      "rex", "do", util.join_path(repo_dir, "lua", "main.lua"),
      "--args", rex.json.encode(args_tbl),
    }, { timeout = 20 })
    if not r then
      return false, nil, "rex.exec returned nil"
    end
    local out = util.trim(r.stdout or "")
    local err = util.trim(r.stderr or "")
    if not r.ok then
      return false, nil, (err ~= "" and err or out)
    end
    local decoded = nil
    if out ~= "" then
      decoded = rex.json.decode(out)
    end
    return true, decoded, err
  end

  local function make_fixture(tmp, name, cfg_overrides, tasks)
    guard_rex_exec_start()
    local cfg, info = H.make_cfg(tmp, {
      tag = name,
      overrides = cfg_overrides,
    })
    local iso_repo, loaded_cfg = H.make_repo_cfg(util.join_path(tmp, "repo-cfg-" .. name), cfg)
    local origin, origin_sha = H.git_repo(util.join_path(tmp, "origin-" .. name))
    local project = util.basename(origin)
    local work = "work-" .. name
    local branch = "aiw/" .. work
    local clone_dir = util.join_path(info.work_root, project, work)
    local cloned = assert(git.clone_local(origin, clone_dir, "main", branch))
    local rdir = state.run_dir(loaded_cfg, project, work)
    util.mkdir_p(rdir)
    local docs_dir = "docs/" .. work
    local spec_rel = util.join_path(docs_dir, "01-spec.md")
    local spec_abs = util.join_path(clone_dir, spec_rel)
    util.atomic_write(spec_abs, "# Spec " .. work .. "\n")
    assert(git.commit_files_in_clone(clone_dir, { spec_rel }, "docs: freeze spec"))

    local st = state.new_state{
      project = project,
      work = work,
      origin_repo = origin,
      clone_dir = clone_dir,
      cloned = true,
      is_git = true,
      base_branch = "main",
      branch = branch,
      docs_dir = docs_dir,
      spec_path = spec_abs,
      session_id = "sess-" .. name,
      discuss_block_id = "blk-discuss-" .. name,
    }
    st.stage = "working"
    tasks = tasks or {
      {
        id = "T1",
        title = "Task 1",
        description = "Implement T1",
        complexity = "simple",
        depends_on = {},
        owns = { "src/t1.lua" },
        test_points = { "t1 passes" },
        accept_cmd = "test -f src/t1.lua",
        status = "done",
        round = 1,
        merged_sha = git.head_sha(clone_dir, branch),
      },
    }
    for _, t in ipairs(tasks) do
      st.tasks[t.id] = util.deepcopy(t)
      st.task_order[#st.task_order + 1] = t.id
    end
    assert_true(state.save(rdir, st))

    return {
      cfg = loaded_cfg,
      iso_repo = iso_repo,
      info = info,
      origin = origin,
      origin_sha = origin_sha,
      project = project,
      work = work,
      branch = branch,
      clone_dir = clone_dir,
      docs_dir = docs_dir,
      rdir = rdir,
      st = st,
      cloned = cloned,
    }
  end

  local function stub_daemon_panes()
    guard_rex_exec_start()
    local spawned = {}
    local closed = {}
    H.stub(rexc, "list_blocks", function()
      return {
        { block_id = "blk-discuss", label = "work : discuss", window_id = "win-1" },
      }
    end)
    H.stub(rexc, "block_exists", function() return false end)
    H.stub(rexc, "close_block", function(_, bid)
      closed[#closed + 1] = bid
      return { ok = true }
    end)
    H.stub(rexc, "spawn_pane", function(opts)
      spawned[#spawned + 1] = opts
      return {
        block_id = "blk-spawn-" .. tostring(#spawned),
        window_id = "win-spawn-" .. tostring(#spawned),
        detached = true,
      }
    end)
    return spawned, closed
  end

  local function finish_active_summary(ctx, text, meta_override)
    local rkey, rec = nil, nil
    for k, v in pairs(ctx.st.active_runs or {}) do
      if v and v.phase == "summary" then
        rkey, rec = k, v
        break
      end
    end
    assert_true(rec ~= nil, "expected an active summary run")
    util.mkdir_p(util.dirname(rec.log_path))
    util.atomic_write(rec.log_path, text or "")
    local meta = meta_override or {
      status = "done",
      exit_code = 0,
      timed_out = false,
      interrupted = false,
      ended_at = os.time(),
    }
    util.write_json(rec.meta_path, meta, false)
    daemon.reconcile_once(ctx)
    return rkey, rec
  end

  local function origin_has_branch(origin_dir, branch_name)
    local r = rex.exec({ "git", "rev-parse", "--verify", "refs/heads/" .. branch_name }, { cwd = origin_dir })
    return r ~= nil and r.ok == true
  end

  -- 1. Happy path: everything passes -> auto acceptance -> auto summary -> auto push-back -> done (no extra gate)
  test("delivery_gate: all-pass normal path auto-summarizes, pushes back, and marks done without extra gates", function()
    local tmp = H.tmpdir("wf-t5-happy")
    local fx = make_fixture(tmp, "happy", {
      auto_push_back_on_complete = true,
      auto_prompt_on_complete = false,
    })
    -- Configure passing project.toml test_cmd
    local ptoml = util.join_path(fx.info.cache_root, fx.project, "project.toml")
    util.atomic_write(ptoml, 'test_cmd = "echo all-tests-green"\n')

    local spawned = stub_daemon_panes()
    local ctx = { cfg = fx.cfg, st = fx.st, rdir = fx.rdir }

    -- Tick 1: runs full acceptance test (passes) and spawns summary without stopping at any gate
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_human, false, "no waiting gate on passing acceptance")
    assert_eq(ctx.st.stage, "summary", "entered summary stage")
    assert_true(type(ctx.st.acceptance) == "table", "st.acceptance recorded")
    assert_eq(ctx.st.acceptance.status, "passed", "acceptance status passed")
    assert_eq(ctx.st.acceptance.ok, true, "acceptance ok true")
    assert_eq(ctx.st.acceptance.exit_code, 0, "acceptance exit_code 0")
    assert_eq(ctx.st.acceptance.timed_out, false, "acceptance timed_out false")
    assert_eq(ctx.st.acceptance.cmd, "echo all-tests-green", "acceptance cmd saved")
    assert_true(util.file_exists(ctx.st.acceptance.log_path), "acceptance log written")
    assert_eq(#spawned, 1, "summary spawned")

    -- Verify summary prompt informs model about auto_push_back_on_complete=true
    local sum_rec = nil
    for _, rec in pairs(ctx.st.active_runs) do sum_rec = rec end
    assert_true(sum_rec.prompt:find("auto_push_back_on_complete=true", 1, true) ~= nil, "summary prompt states auto push-back enabled")

    -- Tick 2: summary completes -> archives, commits 03-summary.md, auto pushes back, marks done
    finish_active_summary(ctx, "# Final Report\n\nAll tests passed.\n")
    assert_eq(ctx.st.stage, "done", "stage is done")
    assert_eq(ctx.st.pushed_back, true, "pushed_back is true")
    assert_eq(ctx.st.waiting_human, false, "no human gate on happy path")
    assert_true(origin_has_branch(fx.origin, fx.branch), "demand branch auto-pushed to origin")
    local cache_sum = util.read_file(util.join_path(fx.rdir, "03-summary.md")) or ""
    assert_true(cache_sum ~= "", "summary archived in run_dir")
    assert_eq(cache_sum:find("编排器自动补充", 1, true), nil, "normal all-green run does not append fallback audit section")
    local branch_sum = git.show_file_at_ref(fx.origin, fx.branch, util.join_path(fx.docs_dir, "03-summary.md"))
    assert_eq(branch_sum, cache_sum, "03-summary.md committed verbatim on pushed branch")
  end)

  -- 2. F008: acceptance test non-zero, timeout, and project.toml parse failure -> acceptance_failed; retry & accept
  test("delivery_gate: acceptance non-zero, timeout, and project.toml parse error halt at acceptance_failed with retry and accept", function()
    -- 2a: Non-zero exit -> acceptance_failed -> fix & retry -> passes
    local tmp1 = H.tmpdir("wf-t5-acc-fail")
    local fx1 = make_fixture(tmp1, "accfail", { auto_push_back_on_complete = true })
    local ptoml1 = util.join_path(fx1.info.cache_root, fx1.project, "project.toml")
    util.atomic_write(ptoml1, 'test_cmd = "echo boom >&2 && exit 2"\n')

    local spawned1 = stub_daemon_panes()
    local ctx1 = { cfg = fx1.cfg, st = fx1.st, rdir = fx1.rdir }
    daemon.reconcile_once(ctx1)

    assert_eq(ctx1.st.waiting_human, true, "halted at waiting gate")
    assert_eq(ctx1.st.waiting_kind, "acceptance_failed", "waiting_kind is acceptance_failed")
    assert_true(util.contains(ctx1.st.waiting_options, "retry"), "offers retry")
    assert_true(util.contains(ctx1.st.waiting_options, "accept"), "offers accept")
    assert_true(util.contains(ctx1.st.waiting_options, "abort"), "offers abort")
    assert_eq(ctx1.st.acceptance.ok, false, "acceptance.ok false")
    assert_eq(ctx1.st.acceptance.exit_code, 2, "acceptance.exit_code 2")
    assert_eq(ctx1.st.acceptance.timed_out, false, "acceptance.timed_out false")
    assert_eq(#spawned1, 0, "summary NOT spawned on acceptance_failed")
    assert_eq(origin_has_branch(fx1.origin, fx1.branch), false, "NOT pushed back on acceptance_failed")

    -- Fix project.toml and run resolve action=retry
    util.atomic_write(ptoml1, 'test_cmd = "echo fixed-ok"\n')
    local ok_ret, ret_res, ret_err = run_main_cmd(fx1.iso_repo, { cmd = "resolve", run_dir = fx1.rdir, action = "retry" })
    assert_true(ok_ret, "resolve retry succeeded: " .. tostring(ret_err))
    assert_eq(ret_res.ok, true, "retry ok")

    daemon.reconcile_once(ctx1)
    assert_eq(ctx1.st.acceptance.status, "passed", "acceptance re-ran and passed")
    assert_eq(ctx1.st.stage, "summary", "proceeded to summary after retry passed")
    assert_eq(#spawned1, 1, "summary spawned")
    finish_active_summary(ctx1, "# Summary after retry\n")
    assert_eq(ctx1.st.stage, "done", "done after retry + summary")
    assert_true(origin_has_branch(fx1.origin, fx1.branch), "pushed back after retry passed")
    H.restore_stubs()

    -- 2b: Timeout -> acceptance_failed -> accept records in state & summary prompt and continues
    local tmp2 = H.tmpdir("wf-t5-acc-timeout")
    local fx2 = make_fixture(tmp2, "acctimeout", { auto_push_back_on_complete = true })
    local ptoml2 = util.join_path(fx2.info.cache_root, fx2.project, "project.toml")
    util.atomic_write(ptoml2, 'test_cmd = "sleep 99"\n')

    local spawned2 = stub_daemon_panes()
    H.stub(verify, "run_shell_check", function(_cwd, _cmd, log_path)
      util.atomic_write(log_path, "TIMED OUT\n")
      return { ok = false, exit_code = 124, timed_out = true, output = "TIMED OUT", signature = "to", log_path = log_path }
    end)
    local ctx2 = { cfg = fx2.cfg, st = fx2.st, rdir = fx2.rdir }
    daemon.reconcile_once(ctx2)

    assert_eq(ctx2.st.waiting_kind, "acceptance_failed", "timeout stops at acceptance_failed")
    assert_eq(ctx2.st.acceptance.status, "timeout", "acceptance status timeout")
    assert_eq(ctx2.st.acceptance.timed_out, true, "acceptance timed_out true")
    assert_eq(#spawned2, 0, "no summary on timeout")
    assert_eq(origin_has_branch(fx2.origin, fx2.branch), false, "no push-back on timeout")

    local ok_acc, acc_res, acc_err = run_main_cmd(fx2.iso_repo, { cmd = "resolve", run_dir = fx2.rdir, action = "accept" })
    assert_true(ok_acc, "resolve accept succeeded: " .. tostring(acc_err))
    assert_eq(acc_res.accepted_gate, "acceptance_failed", "accepted acceptance_failed")

    daemon.reconcile_once(ctx2)
    assert_eq(ctx2.st.stage, "summary", "proceeded to summary after accept")
    assert_eq(#spawned2, 1, "summary spawned after accept")
    local sum_rec2 = nil
    for _, rec in pairs(ctx2.st.active_runs) do sum_rec2 = rec end
    assert_true(sum_rec2.prompt:find("acceptance_failed accepted", 1, true) ~= nil, "summary prompt records accepted failure")
    assert_true(ctx2.st.delivery_acceptances.acceptance_failed.accepted == true, "state records acceptance_failed acceptance")

    finish_active_summary(ctx2, "# Summary with accepted timeout\n")
    assert_eq(ctx2.st.stage, "done", "done after accept + summary")
    assert_true(origin_has_branch(fx2.origin, fx2.branch), "pushed back after accept")
    local sum2_cache = util.read_file(util.join_path(fx2.rdir, "03-summary.md")) or ""
    local sum2_branch = git.show_file_at_ref(fx2.origin, fx2.branch, util.join_path(fx2.docs_dir, "03-summary.md")) or ""
    assert_true(sum2_cache:find("acceptance_failed", 1, true) ~= nil, "cached summary records accepted acceptance_failed")
    assert_true(sum2_branch:find("acceptance_failed", 1, true) ~= nil, "pushed branch summary records accepted acceptance_failed")
    H.restore_stubs()

    -- 2c: Broken project.toml -> acceptance_failed (config_error), NOT treated as unconfigured!
    local tmp3 = H.tmpdir("wf-t5-acc-cfgerr")
    local fx3 = make_fixture(tmp3, "acccfgerr", { auto_push_back_on_complete = true })
    local ptoml3 = util.join_path(fx3.info.cache_root, fx3.project, "project.toml")
    util.atomic_write(ptoml3, "test_cmd = [unterminated\n")

    local spawned3 = stub_daemon_panes()
    local ctx3 = { cfg = fx3.cfg, st = fx3.st, rdir = fx3.rdir }
    daemon.reconcile_once(ctx3)

    assert_eq(ctx3.st.waiting_human, true, "broken project.toml halts at gate")
    assert_eq(ctx3.st.waiting_kind, "acceptance_failed", "broken project.toml sets acceptance_failed")
    assert_eq(ctx3.st.acceptance.status, "config_error", "acceptance status is config_error")
    assert_eq(ctx3.st.acceptance.ok, false, "acceptance.ok is false on config_error")
    assert_eq(#spawned3, 0, "no summary on config_error")
    assert_eq(origin_has_branch(fx3.origin, fx3.branch), false, "no push-back on config_error")
  end)

  -- 3. No test_cmd configured: does not block, warns and tells summary prompt
  test("delivery_gate: missing test_cmd does not block but records warning and informs summary prompt", function()
    local tmp = H.tmpdir("wf-t5-notestcmd")
    local fx = make_fixture(tmp, "notestcmd", { auto_push_back_on_complete = false })
    local spawned = stub_daemon_panes()
    local ctx = { cfg = fx.cfg, st = fx.st, rdir = fx.rdir }

    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_human, false, "does not block when test_cmd unconfigured (got " .. tostring(ctx.st.waiting_kind) .. ": " .. tostring(ctx.st.waiting_reason) .. ")")
    assert_eq(ctx.st.stage, "summary", "proceeds straight to summary")
    assert_eq(ctx.st.acceptance.status, "not_configured", "acceptance status not_configured")
    assert_eq(ctx.st.acceptance.ok, true, "acceptance ok true")

    local has_warn = false
    for _, w in ipairs(ctx.st.warnings or {}) do
      if w:find("未配置全量测试", 1, true) then has_warn = true; break end
    end
    assert_true(has_warn, "warnings explicitly mentions 未配置全量测试")

    local sum_rec = nil
    for _, rec in pairs(ctx.st.active_runs) do sum_rec = rec end
    assert_true(sum_rec ~= nil and sum_rec.prompt:find("未配置全量测试", 1, true) ~= nil, "summary prompt explicitly mentions 未配置全量测试")
    assert_true(sum_rec.prompt:find("auto_push_back_on_complete=false", 1, true) ~= nil, "summary prompt reflects auto_push_back_on_complete=false")
    assert_eq(#spawned, 1, "summary spawned")

    -- Even if model output omits "未配置全量测试", orchestrator deterministically records it in both cache and branch summary
    H.stub(rex.exec, "start", function() return { pid = 99997 } end)
    finish_active_summary(ctx, "# Minimal Summary\n\nTask T1 done.\n")
    local cache_s = util.read_file(util.join_path(fx.rdir, "03-summary.md")) or ""
    local branch_s = git.show_file_at_ref(fx.clone_dir, fx.branch, util.join_path(fx.docs_dir, "03-summary.md")) or ""
    assert_true(cache_s:find("未配置全量测试", 1, true) ~= nil, "cached 03-summary.md includes 未配置全量测试")
    assert_true(branch_s:find("未配置全量测试", 1, true) ~= nil, "branch 03-summary.md includes 未配置全量测试")
  end)

  -- 4. F009: empty summary, write failure, commit failure retry once then summary_failed; nothing-to-commit succeeds
  test("delivery_gate: empty summary, write failure, and commit failure retry once then halt at summary_failed; nothing-to-commit succeeds", function()
    -- 4a: Empty summary retries once then stops at summary_failed; accept allows push-back
    local tmp1 = H.tmpdir("wf-t5-sum-empty")
    local fx1 = make_fixture(tmp1, "sumempty", { auto_push_back_on_complete = true })
    local spawned1 = stub_daemon_panes()
    local ctx1 = { cfg = fx1.cfg, st = fx1.st, rdir = fx1.rdir }

    daemon.reconcile_once(ctx1)
    assert_eq(#spawned1, 1, "summary attempt 1 spawned")
    finish_active_summary(ctx1, "   \n  \n")
    assert_eq(#spawned1, 2, "empty summary auto-retried once (attempt 2)")
    assert_eq(ctx1.st.waiting_human, false, "not waiting yet during retry attempt 2")
    assert_eq(origin_has_branch(fx1.origin, fx1.branch), false, "not pushed on attempt 1 failure")

    finish_active_summary(ctx1, "  ")
    assert_eq(ctx1.st.waiting_human, true, "halted after 2nd empty summary")
    assert_eq(ctx1.st.waiting_kind, "summary_failed", "waiting_kind is summary_failed")
    assert_eq(ctx1.st.summary_path, nil, "summary_path stays nil on failure")
    assert_eq(origin_has_branch(fx1.origin, fx1.branch), false, "no push-back on summary_failed")

    -- Accept summary_failed -> daemon finalizes and auto-pushes!
    local ok_ac, _, ac_err = run_main_cmd(fx1.iso_repo, { cmd = "resolve", run_dir = fx1.rdir, action = "accept" })
    assert_true(ok_ac, "accept summary_failed ok: " .. tostring(ac_err))
    daemon.reconcile_once(ctx1)
    assert_eq(ctx1.st.stage, "done", "done after accepting summary_failed")
    assert_eq(ctx1.st.pushed_back, true, "pushed back after accepting summary_failed")
    assert_true(origin_has_branch(fx1.origin, fx1.branch), "branch delivered after accepting summary_failed")
    H.restore_stubs()

    -- 4b: Write failure retries once then summary_failed
    local tmp2 = H.tmpdir("wf-t5-sum-wfail")
    local fx2 = make_fixture(tmp2, "sumwfail", { auto_push_back_on_complete = true })
    local spawned2 = stub_daemon_panes()
    local ctx2 = { cfg = fx2.cfg, st = fx2.st, rdir = fx2.rdir }

    daemon.reconcile_once(ctx2)
    local orig_atomic = util.atomic_write
    H.stub(util, "atomic_write", function(path, content)
      if type(path) == "string" and util.ends_with(path, "03-summary.md") then
        return nil, "disk full"
      end
      return orig_atomic(path, content)
    end)
    finish_active_summary(ctx2, "# Good Summary\n")
    assert_eq(#spawned2, 2, "write failure auto-retried once")
    finish_active_summary(ctx2, "# Good Summary\n")
    assert_eq(ctx2.st.waiting_kind, "summary_failed", "2nd write failure stops at summary_failed")
    assert_eq(ctx2.st.summary_path, nil, "summary_path nil after write failure")
    assert_eq(origin_has_branch(fx2.origin, fx2.branch), false, "not pushed after write failure")
    H.restore_stubs()

    -- 4c: Commit failure (failing pre-commit hook) retries once then summary_failed; retry after removing hook succeeds
    local tmp3 = H.tmpdir("wf-t5-sum-cfail")
    local fx3 = make_fixture(tmp3, "sumcfail", { auto_push_back_on_complete = true })
    local hook_path = util.join_path(fx3.clone_dir, ".git", "hooks", "pre-commit")
    util.atomic_write(hook_path, "#!/bin/sh\necho 'hook blocked commit' >&2\nexit 1\n")
    rex.exec({ "chmod", "+x", hook_path })

    local spawned3 = stub_daemon_panes()
    local ctx3 = { cfg = fx3.cfg, st = fx3.st, rdir = fx3.rdir }
    daemon.reconcile_once(ctx3)
    finish_active_summary(ctx3, "# Summary Blocked By Hook\n")
    assert_eq(#spawned3, 2, "commit failure auto-retried once")
    finish_active_summary(ctx3, "# Summary Blocked By Hook\n")
    assert_eq(ctx3.st.waiting_kind, "summary_failed", "2nd commit failure stops at summary_failed")
    assert_eq(ctx3.st.summary_path, nil, "summary_path nil after commit failure")
    assert_eq(origin_has_branch(fx3.origin, fx3.branch), false, "not pushed after commit failure")

    -- Remove hook and resolve retry -> succeeds
    os.remove(hook_path)
    local ok_r3, _, r3_err = run_main_cmd(fx3.iso_repo, { cmd = "resolve", run_dir = fx3.rdir, action = "retry" })
    assert_true(ok_r3, "retry summary_failed ok: " .. tostring(r3_err))
    daemon.reconcile_once(ctx3)
    assert_eq(#spawned3, 3, "retry spawned fresh summary")
    finish_active_summary(ctx3, "# Summary Succeeded\n")
    assert_eq(ctx3.st.stage, "done", "done after summary retry succeeded")
    assert_true(origin_has_branch(fx3.origin, fx3.branch), "pushed after summary retry succeeded")
    H.restore_stubs()

    -- 4d: Nothing to commit (identical 03-summary.md already committed) counts as success!
    local tmp4 = H.tmpdir("wf-t5-sum-noop")
    local fx4 = make_fixture(tmp4, "sumnoop", { auto_push_back_on_complete = true })
    util.atomic_write(util.join_path(fx4.info.cache_root, fx4.project, "project.toml"), 'test_cmd = "echo ok"\n')
    local sum_rel = util.join_path(fx4.docs_dir, "03-summary.md")
    local identical_body = "# Identical Summary\n\nNo diff needed.\n"
    util.atomic_write(util.join_path(fx4.clone_dir, sum_rel), identical_body)
    assert(git.commit_files_in_clone(fx4.clone_dir, { sum_rel }, "docs: pre-existing summary"))
    local head_before_sum = git.head_sha(fx4.clone_dir, fx4.branch)

    local spawned4 = stub_daemon_panes()
    local ctx4 = { cfg = fx4.cfg, st = fx4.st, rdir = fx4.rdir }
    daemon.reconcile_once(ctx4)
    assert_eq(#spawned4, 1, "summary spawned for noop test")
    finish_active_summary(ctx4, identical_body)
    assert_eq(ctx4.st.stage, "done", "nothing-to-commit summary treated as success")
    assert_eq(ctx4.st.pushed_back, true, "auto pushed back on nothing-to-commit summary")
    assert_eq(git.head_sha(fx4.clone_dir, fx4.branch), head_before_sum, "no redundant commit created when summary unchanged")
    assert_true(origin_has_branch(fx4.origin, fx4.branch), "branch pushed on nothing-to-commit summary")
  end)

  -- 5. F080: partial_delivery halts & accepts; nothing_delivered halts & refuses accept; board separates done vs skipped
  test("delivery_gate: partial_delivery requires accept, nothing_delivered disallows accept, and board separates done vs skipped", function()
    -- 5a: T1 done, T2 skipped -> partial_delivery -> board shows 1/2 (50%) and 跳过:1
    local tmp1 = H.tmpdir("wf-t5-partial")
    local fx1 = make_fixture(tmp1, "partial", { auto_push_back_on_complete = true }, {
      { id = "T1", title = "Done task", description = "d1", complexity = "simple", depends_on = {}, owns = { "a.lua" }, test_points = { "ok" }, accept_cmd = "true", status = "done", round = 1 },
      { id = "T2", title = "Skipped task", description = "d2", complexity = "simple", depends_on = {}, owns = { "b.lua" }, test_points = { "ok" }, accept_cmd = "true", status = "skipped", round = 0 },
    })

    -- Check board rendering separates done and skipped (NOT 100%)
    local box_lines = board.render_run_box(fx1.cfg, fx1.rdir, fx1.st, {
      columns = 104,
      rows = 18,
      inspect_worktrees = false,
      inspect_artifacts = false,
    })
    local joined_box = table.concat(box_lines, "\n")
    assert_true(joined_box:find("1/2 (50%)", 1, true) ~= nil, "board shows 1/2 (50%), not counting skipped as done")
    assert_true(joined_box:find("跳过:1", 1, true) ~= nil, "board explicitly shows 跳过:1")

    local spawned1 = stub_daemon_panes()
    local ctx1 = { cfg = fx1.cfg, st = fx1.st, rdir = fx1.rdir }
    daemon.reconcile_once(ctx1)

    assert_eq(ctx1.st.waiting_human, true, "partial_delivery pauses run")
    assert_eq(ctx1.st.waiting_kind, "partial_delivery", "waiting_kind is partial_delivery")
    assert_true(util.contains(ctx1.st.waiting_options, "retry"), "partial_delivery offers retry")
    assert_true(util.contains(ctx1.st.waiting_options, "accept"), "partial_delivery offers accept")
    assert_true(util.contains(ctx1.st.waiting_options, "abort"), "partial_delivery offers abort")
    assert_eq(#spawned1, 0, "summary NOT spawned before partial_delivery accepted")
    assert_eq(origin_has_branch(fx1.origin, fx1.branch), false, "not pushed before partial_delivery accepted")

    -- wf push-back refused while partial_delivery unaccepted
    local ok_pb_early, _, pb_early_err = run_main_cmd(fx1.iso_repo, { cmd = "push-back", run_dir = fx1.rdir, skip_prompt = true })
    assert_eq(ok_pb_early, false, "wf push-back refused on unaccepted partial_delivery")
    assert_true(pb_early_err:find("跳过", 1, true) ~= nil, "refusal mentions skipped tasks")

    -- Accept partial_delivery -> daemon proceeds to summary -> pushes back!
    local ok_ac1, ac1_res, ac1_err = run_main_cmd(fx1.iso_repo, { cmd = "resolve", run_dir = fx1.rdir, action = "accept" })
    assert_true(ok_ac1, "accept partial_delivery succeeded: " .. tostring(ac1_err))
    assert_eq(ac1_res.accepted_gate, "partial_delivery", "accepted_gate recorded")

    daemon.reconcile_once(ctx1)
    assert_eq(ctx1.st.stage, "summary", "entered summary after accepting partial_delivery")
    local sum_rec = nil
    for _, rec in pairs(ctx1.st.active_runs) do sum_rec = rec end
    assert_true(sum_rec ~= nil and sum_rec.prompt:find("部分交付", 1, true) ~= nil, "summary prompt notes 部分交付")
    finish_active_summary(ctx1, "# Partial Delivery Summary\n")
    assert_eq(ctx1.st.stage, "done", "done after partial_delivery accepted + summary")
    assert_eq(ctx1.st.pushed_back, true, "pushed back after partial_delivery accepted")
    assert_true(origin_has_branch(fx1.origin, fx1.branch), "branch pushed to origin")
    local psum_cache = util.read_file(util.join_path(fx1.rdir, "03-summary.md")) or ""
    local psum_branch = git.show_file_at_ref(fx1.origin, fx1.branch, util.join_path(fx1.docs_dir, "03-summary.md")) or ""
    for label, txt in pairs({ cache = psum_cache, branch = psum_branch }) do
      assert_true(txt:find("部分交付", 1, true) ~= nil, label .. " summary contains 部分交付")
      assert_true(txt:find("T2", 1, true) ~= nil, label .. " summary lists skipped task T2")
      assert_true(txt:find("partial_delivery", 1, true) ~= nil, label .. " summary records partial_delivery acceptance")
    end
    H.restore_stubs()

    -- 5b: All tasks skipped -> nothing_delivered, offers retry & abort, NO accept option, resolve action=accept errors!
    local tmp2 = H.tmpdir("wf-t5-nothing")
    local fx2 = make_fixture(tmp2, "nothing", { auto_push_back_on_complete = true }, {
      { id = "T1", title = "Skip 1", description = "d1", complexity = "simple", depends_on = {}, owns = { "a.lua" }, test_points = { "ok" }, accept_cmd = "true", status = "skipped", round = 0 },
      { id = "T2", title = "Skip 2", description = "d2", complexity = "simple", depends_on = {}, owns = { "b.lua" }, test_points = { "ok" }, accept_cmd = "true", status = "skipped", round = 0 },
    })
    local spawned2 = stub_daemon_panes()
    local ctx2 = { cfg = fx2.cfg, st = fx2.st, rdir = fx2.rdir }
    daemon.reconcile_once(ctx2)

    assert_eq(ctx2.st.waiting_human, true, "nothing_delivered pauses run")
    assert_eq(ctx2.st.waiting_kind, "nothing_delivered", "waiting_kind is nothing_delivered")
    assert_true(util.contains(ctx2.st.waiting_options, "retry"), "nothing_delivered offers retry")
    assert_true(util.contains(ctx2.st.waiting_options, "abort"), "nothing_delivered offers abort")
    assert_eq(util.contains(ctx2.st.waiting_options, "accept"), false, "nothing_delivered MUST NOT offer accept")
    assert_eq(#spawned2, 0, "no summary spawned on nothing_delivered")
    assert_eq(origin_has_branch(fx2.origin, fx2.branch), false, "not pushed on nothing_delivered")

    local ok_bad_ac, _, bad_ac_err = run_main_cmd(fx2.iso_repo, { cmd = "resolve", run_dir = fx2.rdir, action = "accept" })
    assert_eq(ok_bad_ac, false, "resolve action=accept MUST fail on nothing_delivered")
    assert_true(bad_ac_err:find("nothing_delivered", 1, true) ~= nil, "error explains nothing_delivered cannot be accepted")

    local ok_bad_pb, _, _ = run_main_cmd(fx2.iso_repo, { cmd = "push-back", run_dir = fx2.rdir, skip_prompt = true })
    assert_eq(ok_bad_pb, false, "wf push-back MUST fail on nothing_delivered")
  end)

  -- 6. F080: approved_tasks comma-separated string parsing & pre-clone validation
  test("delivery_gate: approved_tasks parses comma-separated string and rejects empty, unknown, or non-closed deps before clone", function()
    local tmp = H.tmpdir("wf-t5-approve")
    local cfg, info = H.make_cfg(tmp, { tag = "approve" })
    local iso_repo, loaded_cfg = H.make_repo_cfg(util.join_path(tmp, "repo-cfg-approve"), cfg)
    local origin = H.git_repo(util.join_path(tmp, "origin-approve"))
    local project = util.basename(origin)
    local work = "approve-check"
    local rdir = state.run_dir(loaded_cfg, project, work)
    util.mkdir_p(rdir)
    local spec_path = util.join_path(rdir, "01-spec.md")
    util.atomic_write(spec_path, "# Spec\n")

    local st = state.new_state{
      project = project,
      work = work,
      origin_repo = origin,
      clone_dir = nil,
      cloned = false,
      is_git = true,
      base_branch = "main",
      branch = "aiw/" .. work,
      docs_dir = "docs/" .. work,
      spec_path = spec_path,
      session_id = "sess-approve",
    }
    st.stage = "plan"
    assert_true(state.save(rdir, st))

    local plan_path = util.join_path(rdir, "02-plan.json")
    util.write_json(plan_path, {
      summary = "3-task DAG",
      tasks = {
        { id = "T1", title = "Base", description = "d1", complexity = "simple", depends_on = {}, owns = { "a.lua" }, test_points = { "ok" }, accept_cmd = "test -f a.lua" },
        { id = "T2", title = "Mid", description = "d2", complexity = "simple", depends_on = { "T1" }, owns = { "b.lua" }, test_points = { "ok" }, accept_cmd = "test -f b.lua" },
        { id = "T3", title = "Other", description = "d3", complexity = "simple", depends_on = {}, owns = { "c.lua" }, test_points = { "ok" }, accept_cmd = "test -f c.lua" },
      },
    }, true)

    local ok_lp, _, lp_err = run_main_cmd(iso_repo, { cmd = "load-plan", run_dir = rdir, plan_path = plan_path })
    assert_true(ok_lp, "load-plan ok: " .. tostring(lp_err))

    local expected_clone_dir = util.join_path(info.work_root, project, work)

    -- Empty string
    local ok_empty, _, err_empty = run_main_cmd(iso_repo, { cmd = "approve-plan", run_dir = rdir, approved_tasks = "" })
    assert_eq(ok_empty, false, "empty string approved_tasks rejected")
    assert_true(err_empty:find("empty", 1, true) ~= nil, "empty error message clear")
    assert_eq(util.file_exists(util.join_path(expected_clone_dir, ".git")), false, "no clone created on empty string")

    -- Empty array
    local ok_empty_arr = run_main_cmd(iso_repo, { cmd = "approve-plan", run_dir = rdir, approved_tasks = {} })
    assert_eq(ok_empty_arr, false, "empty table approved_tasks rejected")
    assert_eq(util.file_exists(util.join_path(expected_clone_dir, ".git")), false, "no clone created on empty table")

    -- Unknown task ID
    local ok_unk, _, err_unk = run_main_cmd(iso_repo, { cmd = "approve-plan", run_dir = rdir, approved_tasks = "T1, T99" })
    assert_eq(ok_unk, false, "unknown task ID rejected")
    assert_true(err_unk:find("T99", 1, true) ~= nil, "error names unknown task T99")
    assert_eq(util.file_exists(util.join_path(expected_clone_dir, ".git")), false, "no clone created on unknown task")

    -- Non-closed dependency (T2 depends on T1, T1 not approved)
    local ok_dep, _, err_dep = run_main_cmd(iso_repo, { cmd = "approve-plan", run_dir = rdir, approved_tasks = "T2" })
    assert_eq(ok_dep, false, "dependency non-closure rejected")
    assert_true(err_dep:find("T1", 1, true) ~= nil and err_dep:find("T2", 1, true) ~= nil, "error names T2 -> T1 dependency")
    assert_eq(util.file_exists(util.join_path(expected_clone_dir, ".git")), false, "no clone created on dependency violation")

    -- Verify state still uncloned and all tasks still pending
    local st_still_plan = assert(state.load(rdir))
    assert_eq(st_still_plan.cloned, false, "st.cloned still false after rejected approvals")
    assert_eq(st_still_plan.tasks.T1.status, "pending", "T1 still pending")
    assert_eq(st_still_plan.tasks.T2.status, "pending", "T2 still pending")
    assert_eq(st_still_plan.tasks.T3.status, "pending", "T3 still pending")

    -- Valid comma-separated string "T1, T2" -> succeeds, clones, marks T3 skipped!
    local ok_good, good_res, good_err = run_main_cmd(iso_repo, { cmd = "approve-plan", run_dir = rdir, approved_tasks = "T1, T2" })
    assert_true(ok_good, "valid comma-separated approved_tasks succeeded: " .. tostring(good_err))
    assert_eq(good_res.stage, "dispatch", "moved to dispatch")
    assert_true(util.file_exists(util.join_path(expected_clone_dir, ".git")), "clone created on valid approval")
    local st_after = assert(state.load(rdir))
    assert_eq(st_after.tasks.T1.status, "pending", "T1 approved (pending)")
    assert_eq(st_after.tasks.T2.status, "pending", "T2 approved (pending)")
    assert_eq(st_after.tasks.T3.status, "skipped", "T3 not in approved_tasks -> skipped")
  end)

  -- 7. F018: wf push-back refused in dispatch/working/active_runs/frozen/paused; state, clone, origin untouched; menu filters pushable runs
  test("delivery_gate: wf push-back refuses dispatch, working, active runs, and frozen runs without mutating state, clone, or origin; menu lists only pushable runs", function()
    local tmp = H.tmpdir("wf-t5-pb-refuse")
    local fx = make_fixture(tmp, "pbrefuse", { auto_push_back_on_complete = false }, {
      { id = "T1", title = "Pending T1", description = "d1", complexity = "simple", depends_on = {}, owns = { "a.lua" }, test_points = { "ok" }, accept_cmd = "true", status = "pending", round = 0 },
    })

    -- Put staged + untracked invariants in origin
    util.write_file(util.join_path(fx.origin, "staged.txt"), "idx-v1\n")
    rex.exec({ "git", "add", "staged.txt" }, { cwd = fx.origin })
    local origin_cached_0 = rex.exec({ "git", "diff", "--cached" }, { cwd = fx.origin }).stdout
    local origin_refs_0 = rex.exec({ "git", "show-ref" }, { cwd = fx.origin }).stdout
    local origin_untracked = util.join_path(fx.origin, "notes.tmp")
    util.write_file(origin_untracked, "keep-me\n")
    local clone_head_0 = git.head_sha(fx.clone_dir, fx.branch)

    local function assert_refused_and_unchanged(label, expected_substr)
      local st_raw_before = util.read_file(state.state_path(fx.rdir))
      local ok_pb, _, err_pb = run_main_cmd(fx.iso_repo, { cmd = "push-back", run_dir = fx.rdir, skip_prompt = true })
      assert_eq(ok_pb, false, label .. ": push-back must be refused")
      assert_true(err_pb:find(expected_substr, 1, true) ~= nil, label .. ": error lists reason (" .. tostring(err_pb) .. ")")
      assert_eq(util.read_file(state.state_path(fx.rdir)), st_raw_before, label .. ": state.json unchanged")
      assert_eq(git.head_sha(fx.clone_dir, fx.branch), clone_head_0, label .. ": clone HEAD unchanged")
      assert_eq(git.head_sha(fx.origin, "HEAD"), fx.origin_sha, label .. ": origin HEAD unchanged")
      assert_eq(rex.exec({ "git", "show-ref" }, { cwd = fx.origin }).stdout, origin_refs_0, label .. ": origin refs unchanged")
      assert_eq(rex.exec({ "git", "diff", "--cached" }, { cwd = fx.origin }).stdout, origin_cached_0, label .. ": origin index unchanged")
      assert_eq(util.read_file(origin_untracked), "keep-me\n", label .. ": origin untracked unchanged")
    end

    -- Case A: dispatch stage
    fx.st.stage = "dispatch"
    assert_true(state.save(fx.rdir, fx.st))
    assert_refused_and_unchanged("dispatch stage", "dispatch")

    -- Case B: working stage + active_runs
    fx.st.stage = "working"
    fx.st.tasks.T1.status = "working"
    fx.st.active_runs = {
      ["T1:code_simple:1:100"] = { task_id = "T1", phase = "code", role = "code_simple" },
    }
    assert_true(state.save(fx.rdir, fx.st))
    assert_refused_and_unchanged("working + active_runs", "正在运行的模型调用")

    -- Case C: frozen even when T1 done, acceptance recorded, & summary committed
    fx.st.active_runs = {}
    fx.st.tasks.T1.status = "done"
    local acc_sha_c = git.head_sha(fx.clone_dir, fx.branch)
    fx.st.acceptance = {
      status = "not_configured",
      ok = true,
      configured = false,
      branch_sha = acc_sha_c,
      at = util.now_iso(),
    }
    local sum_rel_c = util.join_path(fx.docs_dir, "03-summary.md")
    local sum_path = util.join_path(fx.rdir, "03-summary.md")
    util.atomic_write(util.join_path(fx.clone_dir, sum_rel_c), "# Summary\n\n未配置全量测试。\n")
    util.atomic_write(sum_path, "# Summary\n\n未配置全量测试。\n")
    assert(git.commit_files_in_clone(fx.clone_dir, { sum_rel_c }, "docs: add summary"))
    clone_head_0 = git.head_sha(fx.clone_dir, fx.branch)
    fx.st.summary_path = sum_path
    fx.st.stage = "summary"
    fx.st.freeze_dispatch = true
    fx.st.freeze_reason = "CR-001 pending"
    assert_true(state.save(fx.rdir, fx.st))
    assert_refused_and_unchanged("frozen", "冻结")

    -- Case D: conductor_paused
    fx.st.freeze_dispatch = false
    fx.st.freeze_reason = nil
    fx.st.conductor_paused = true
    assert_true(state.save(fx.rdir, fx.st))
    assert_refused_and_unchanged("conductor_paused", "conductor_paused")

    -- Menu pushable list: currently 0 pushable while conductor_paused; once unpaused, appears as the ONLY pushable run!
    local pushable_0 = delivery.list_pushable_runs(fx.cfg)
    assert_eq(#pushable_0, 0, "no pushable runs while paused")

    fx.st.conductor_paused = false
    assert_true(state.save(fx.rdir, fx.st))
    local pushable_1 = delivery.list_pushable_runs(fx.cfg)
    assert_eq(#pushable_1, 1, "deliverable run appears in pushable menu list")
    assert_eq(pushable_1[1].rdir, fx.rdir, "exact deliverable run listed")
  end)

  -- 8. F018 / F063: successful push-back + idempotent repeat push-back + origin HEAD/index/untracked invariants
  test("delivery_gate: push-back succeeds when deliverable, repeat push-back is idempotent, and origin HEAD/index/untracked remain unchanged", function()
    local tmp = H.tmpdir("wf-t5-pb-ok")
    local fx = make_fixture(tmp, "pbok", { auto_push_back_on_complete = false })

    -- Commit task change & summary in clone
    util.atomic_write(util.join_path(fx.clone_dir, "src/t1.lua"), "return 42\n")
    local t1_sha = assert(git.commit_files_in_clone(fx.clone_dir, { "src/t1.lua" }, "T1: add t1"))
    local sum_rel = util.join_path(fx.docs_dir, "03-summary.md")
    local sum_cache = util.join_path(fx.rdir, "03-summary.md")
    util.atomic_write(util.join_path(fx.clone_dir, sum_rel), "# Deliverable Summary\n\n未配置全量测试。\n")
    util.atomic_write(sum_cache, "# Deliverable Summary\n\n未配置全量测试。\n")
    assert(git.commit_files_in_clone(fx.clone_dir, { sum_rel }, "docs: add summary"))

    fx.st.tasks.T1.merged_sha = t1_sha
    fx.st.acceptance = { status = "not_configured", ok = true, configured = false, branch_sha = t1_sha, at = util.now_iso() }
    fx.st.summary_path = sum_cache
    fx.st.stage = "summary"
    assert_true(state.save(fx.rdir, fx.st))

    -- Set up origin invariants: staged file + untracked file
    local origin_branch_0 = util.trim(rex.exec({ "git", "symbolic-ref", "--short", "HEAD" }, { cwd = fx.origin }).stdout)
    local origin_head_0 = git.head_sha(fx.origin, "HEAD")
    util.atomic_write(util.join_path(fx.origin, "origin-staged.txt"), "staged-data\n")
    rex.exec({ "git", "add", "origin-staged.txt" }, { cwd = fx.origin })
    local origin_cached_0 = rex.exec({ "git", "diff", "--cached" }, { cwd = fx.origin }).stdout
    local origin_untracked = util.join_path(fx.origin, "origin-untracked.txt")
    util.atomic_write(origin_untracked, "untracked-data\n")

    -- 1st push-back
    local ok1, res1, err1 = run_main_cmd(fx.iso_repo, { cmd = "push-back", run_dir = fx.rdir, skip_prompt = true })
    assert_true(ok1, "1st push-back succeeded: " .. tostring(err1))
    assert_eq(res1.ok, true, "res1.ok true")
    assert_true(origin_has_branch(fx.origin, fx.branch), "branch pushed to origin")

    local st_done = assert(state.load(fx.rdir))
    assert_eq(st_done.stage, "done", "stage=done")
    assert_eq(st_done.pushed_back, true, "pushed_back=true")

    -- Verify origin invariants
    assert_eq(util.trim(rex.exec({ "git", "symbolic-ref", "--short", "HEAD" }, { cwd = fx.origin }).stdout), origin_branch_0, "origin branch unchanged")
    assert_eq(git.head_sha(fx.origin, "HEAD"), origin_head_0, "origin HEAD SHA unchanged")
    assert_eq(rex.exec({ "git", "diff", "--cached" }, { cwd = fx.origin }).stdout, origin_cached_0, "origin staged index unchanged")
    assert_eq(util.read_file(origin_untracked), "untracked-data\n", "origin untracked content unchanged")

    -- 2nd (repeat) push-back while clone exists -> still succeeds!
    local ok2, res2, err2 = run_main_cmd(fx.iso_repo, { cmd = "push-back", run_dir = fx.rdir, skip_prompt = true })
    assert_true(ok2, "repeat push-back with clone succeeded: " .. tostring(err2))
    assert_eq(res2.ok, true, "repeat push-back ok")
    assert_eq(res2.already_pushed, true, "repeat push-back reports already_pushed")

    -- Cleanup clone only, then 3rd (repeat) push-back -> still succeeds!
    local ok_cl = run_main_cmd(fx.iso_repo, { cmd = "cleanup", run_dir = fx.rdir, mode = "clone" })
    assert_true(ok_cl, "cleanup clone succeeded")
    local ok3, res3, err3 = run_main_cmd(fx.iso_repo, { cmd = "push-back", run_dir = fx.rdir, skip_prompt = true })
    assert_true(ok3, "repeat push-back after clone cleanup succeeded: " .. tostring(err3))
    assert_eq(res3.ok, true, "repeat push-back after cleanup ok")
    assert_eq(res3.already_pushed, true, "repeat push-back after cleanup reports already_pushed")

    -- Done & pushed run must NOT appear in pushable menu list
    local pushable_done = delivery.list_pushable_runs(fx.cfg)
    assert_eq(#pushable_done, 0, "already-done run excluded from pushable menu list")
  end)

  -- 9. Post-acceptance commit outside docs_dir is rejected (while docs_dir-only commit is allowed)
  test("delivery_gate: rejects delivery when post-acceptance commits modify files outside docs_dir", function()
    local tmp = H.tmpdir("wf-t5-post-acc")
    local fx = make_fixture(tmp, "postacc", { auto_push_back_on_complete = true })

    local acc_sha = git.head_sha(fx.clone_dir, fx.branch)
    local sum_rel = util.join_path(fx.docs_dir, "03-summary.md")
    local sum_cache = util.join_path(fx.rdir, "03-summary.md")
    util.atomic_write(util.join_path(fx.clone_dir, sum_rel), "# Summary\n")
    util.atomic_write(sum_cache, "# Summary\n")
    assert(git.commit_files_in_clone(fx.clone_dir, { sum_rel }, "docs: add summary"))

    fx.st.acceptance = {
      status = "passed",
      ok = true,
      configured = true,
      cmd = "echo ok",
      exit_code = 0,
      timed_out = false,
      branch_sha = acc_sha,
      at = util.now_iso(),
    }
    fx.st.summary_path = sum_cache
    fx.st.stage = "summary"
    assert_true(state.save(fx.rdir, fx.st))

    -- Docs-only commit after acceptance is ALLOWED
    local ok_docs, reasons_docs = delivery.check(fx.cfg, fx.rdir, fx.st)
    assert_true(ok_docs, "docs_dir-only commit after acceptance allowed: " .. table.concat(reasons_docs or {}, "; "))

    -- Commit a file with a sibling prefix (docs/<work>-other/evil.md) -> OUTSIDE docs_dir -> REJECTED!
    local sibling_rel = fx.docs_dir .. "-other/evil.md"
    util.atomic_write(util.join_path(fx.clone_dir, sibling_rel), "sneaky\n")
    assert(git.commit_files_in_clone(fx.clone_dir, { sibling_rel }, "chore: sneaky sibling"))

    local ok_sib, reasons_sib = delivery.check(fx.cfg, fx.rdir, fx.st)
    assert_eq(ok_sib, false, "sibling prefix outside docs_dir rejected")
    assert_true(table.concat(reasons_sib, " "):find(sibling_rel, 1, true) ~= nil, "reason names sibling file")

    -- Commit a source code file outside docs_dir -> both wf push-back and daemon refuse delivery!
    util.atomic_write(util.join_path(fx.clone_dir, "src/post_accept.lua"), "return 'untested'\n")
    assert(git.commit_files_in_clone(fx.clone_dir, { "src/post_accept.lua" }, "feat: untested change after acceptance"))

    local ok_pb, _, err_pb = run_main_cmd(fx.iso_repo, { cmd = "push-back", run_dir = fx.rdir, skip_prompt = true })
    assert_eq(ok_pb, false, "wf push-back refused after non-docs commit")
    assert_true(err_pb:find("src/post_accept.lua", 1, true) ~= nil, "push-back refusal names src/post_accept.lua")
    assert_eq(origin_has_branch(fx.origin, fx.branch), false, "origin untouched")

    stub_daemon_panes()
    local ctx = { cfg = fx.cfg, st = fx.st, rdir = fx.rdir }
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_human, true, "daemon halts instead of auto-pushing")
    assert_eq(ctx.st.waiting_kind, "delivery_blocked", "daemon sets delivery_blocked gate")
    assert_eq(ctx.st.pushed_back, nil, "daemon did NOT push back")
    assert_eq(origin_has_branch(fx.origin, fx.branch), false, "origin still has no branch")
  end)

  -- 10. F009: auto_push_back_on_complete and auto_close_finished_workers are independent of auto_prompt_on_complete
  test("delivery_gate: auto_push_back_on_complete and auto_close_finished_workers are decoupled from auto_prompt_on_complete", function()
    -- 10a: auto_push=true, auto_prompt=false -> DOES auto push-back!
    local tmp1 = H.tmpdir("wf-t5-sw-push-on")
    local fx1 = make_fixture(tmp1, "swpushon", {
      auto_push_back_on_complete = true,
      auto_prompt_on_complete = false,
      force_auto_push_back = false,
    })
    stub_daemon_panes()
    local ctx1 = { cfg = fx1.cfg, st = fx1.st, rdir = fx1.rdir }
    daemon.reconcile_once(ctx1)
    finish_active_summary(ctx1, "# Summary Push On\n")
    assert_eq(ctx1.st.stage, "done", "auto_push=true + auto_prompt=false pushes back and marks done")
    assert_eq(ctx1.st.pushed_back, true, "pushed_back=true")
    assert_true(origin_has_branch(fx1.origin, fx1.branch), "branch pushed to origin")
    H.restore_stubs()

    -- 10b: auto_push=false, auto_prompt=true (even with legacy force_auto_push_back=true) -> does NOT auto push-back!
    local tmp2 = H.tmpdir("wf-t5-sw-push-off")
    local fx2 = make_fixture(tmp2, "swpushoff", {
      auto_push_back_on_complete = false,
      auto_prompt_on_complete = true,
      force_auto_push_back = true,
    })
    stub_daemon_panes()
    -- Prevent rex.exec.start from spawning modal acceptance popup in unit test
    H.stub(rex.exec, "start", function() return { pid = 99999 } end)
    local ctx2 = { cfg = fx2.cfg, st = fx2.st, rdir = fx2.rdir }
    daemon.reconcile_once(ctx2)
    finish_active_summary(ctx2, "# Summary Push Off\n")
    assert_eq(ctx2.st.stage, "summary", "auto_push=false stays in summary even when auto_prompt=true")
    assert_eq(ctx2.st.pushed_back, nil, "pushed_back stays nil")
    assert_eq(ctx2.st.waiting_kind, "acceptance", "waits at acceptance gate for manual push-back")
    assert_eq(origin_has_branch(fx2.origin, fx2.branch), false, "branch NOT pushed")
    H.restore_stubs()

    -- 10c: auto_close_finished_workers=true + auto_prompt_on_complete=false -> DOES close finished worker!
    local tmp3 = H.tmpdir("wf-t5-sw-close-on")
    local fx3 = make_fixture(tmp3, "swcloseon", {
      auto_close_finished_workers = true,
      auto_prompt_on_complete = false,
      force_close_workers = false,
      auto_push_back_on_complete = false,
    })
    local _, closed3 = stub_daemon_panes()
    local ctx3 = { cfg = fx3.cfg, st = fx3.st, rdir = fx3.rdir }
    daemon.reconcile_once(ctx3)
    finish_active_summary(ctx3, "# Close Worker Test\n")
    assert_true(#closed3 >= 1, "auto_close=true + auto_prompt=false closes finished worker block")
    H.restore_stubs()

    -- 10d: auto_close_finished_workers=false + auto_prompt_on_complete=true -> does NOT close finished worker!
    local tmp4 = H.tmpdir("wf-t5-sw-close-off")
    local fx4 = make_fixture(tmp4, "swcloseoff", {
      auto_close_finished_workers = false,
      auto_prompt_on_complete = true,
      auto_push_back_on_complete = false,
    })
    local _, closed4 = stub_daemon_panes()
    H.stub(rex.exec, "start", function() return { pid = 99998 } end)
    local ctx4 = { cfg = fx4.cfg, st = fx4.st, rdir = fx4.rdir }
    daemon.reconcile_once(ctx4)
    finish_active_summary(ctx4, "# No Close Worker Test\n")
    assert_eq(#closed4, 0, "auto_close=false + auto_prompt=true does NOT close finished worker block")
    H.restore_stubs()

    -- 10e: Legacy config containing force_auto_push_back loads without error
    local tmp5 = H.tmpdir("wf-t5-legacy-cfg")
    local cfg5 = H.make_cfg(tmp5, { tag = "legcfg", overrides = { force_auto_push_back = true } })
    local _, loaded5 = H.make_repo_cfg(util.join_path(tmp5, "repo-legcfg"), cfg5)
    assert_true(loaded5 ~= nil, "legacy config with force_auto_push_back loads cleanly")
  end)

  -- 11. Daemon restart preserves delivery gates without duplicate notifications or duplicate push-backs; legacy state.json safe defaults
  test("delivery_gate: daemon restart preserves gates without duplicate notifications or duplicate push-back, and handles legacy state.json", function()
    -- 11a: Gate restart idempotence (acceptance_failed)
    local tmp1 = H.tmpdir("wf-t5-restart-gate")
    local fx1 = make_fixture(tmp1, "rstrtgate", {
      auto_push_back_on_complete = true,
      notify_conductor_on_gate = true,
      auto_prompt_on_complete = true,
    })
    local ptoml1 = util.join_path(fx1.info.cache_root, fx1.project, "project.toml")
    util.atomic_write(ptoml1, 'test_cmd = "exit 3"\n')

    local alert_calls = 0
    local push_calls = 0
    stub_daemon_panes()
    H.stub(rex.exec, "start", function(argv)
      alert_calls = alert_calls + 1
      return { pid = 88000 + alert_calls, argv = argv }
    end)
    local orig_push = git.push_back_to_origin
    H.stub(git, "push_back_to_origin", function(...)
      push_calls = push_calls + 1
      return orig_push(...)
    end)

    -- Daemon boot #1: hits acceptance_failed and fires exactly 1 notification
    local ctx1 = { cfg = fx1.cfg, st = assert(state.load(fx1.rdir)), rdir = fx1.rdir }
    daemon.reconcile_once(ctx1)
    assert_eq(ctx1.st.waiting_human, true, "boot #1 halted at acceptance_failed")
    assert_eq(ctx1.st.waiting_kind, "acceptance_failed", "boot #1 waiting_kind")
    assert_eq(alert_calls, 1, "boot #1 sent exactly 1 gate alert")
    assert_eq(push_calls, 0, "boot #1 did not push")

    -- Simulate daemon restart #2 and #3 (fresh ctx reloaded from disk)
    for boot = 2, 3 do
      local restarted = { cfg = fx1.cfg, st = assert(state.load(fx1.rdir)), rdir = fx1.rdir }
      daemon.reconcile_once(restarted)
      assert_eq(restarted.st.waiting_human, true, "boot #" .. boot .. " gate still present")
      assert_eq(restarted.st.waiting_kind, "acceptance_failed", "boot #" .. boot .. " waiting_kind preserved")
      assert_eq(alert_calls, 1, "boot #" .. boot .. " did NOT duplicate notification")
      assert_eq(push_calls, 0, "boot #" .. boot .. " did NOT push back")
    end
    H.restore_stubs()

    -- 11b: Completed & pushed run does NOT push back again or re-notify after daemon restart
    local tmp2 = H.tmpdir("wf-t5-restart-done")
    local fx2 = make_fixture(tmp2, "rstrtdone", { auto_push_back_on_complete = true })
    stub_daemon_panes()
    local push_count2 = 0
    local orig_push2 = git.push_back_to_origin
    H.stub(git, "push_back_to_origin", function(...)
      push_count2 = push_count2 + 1
      return orig_push2(...)
    end)

    local ctx2 = { cfg = fx2.cfg, st = assert(state.load(fx2.rdir)), rdir = fx2.rdir }
    daemon.reconcile_once(ctx2)
    finish_active_summary(ctx2, "# Done Summary\n")
    assert_eq(ctx2.st.stage, "done", "reached done")
    assert_eq(push_count2, 1, "pushed back exactly once")

    -- Restart daemon twice after done -> zero extra pushes!
    for _ = 1, 2 do
      local restarted2 = { cfg = fx2.cfg, st = assert(state.load(fx2.rdir)), rdir = fx2.rdir }
      daemon.reconcile_once(restarted2)
      assert_eq(restarted2.st.stage, "done", "remains done after restart")
      assert_eq(push_count2, 1, "no duplicate push-back on daemon restart")
    end
    H.restore_stubs()

    -- 11c: Legacy state.json missing acceptance and delivery_acceptances loads cleanly with safe defaults
    local tmp3 = H.tmpdir("wf-t5-legacy-st")
    local rdir3 = util.join_path(tmp3, "legacy-run")
    util.mkdir_p(rdir3)
    util.write_json(state.state_path(rdir3), {
      schema_version = 2,
      run_id = "p/legacy",
      project = "p",
      work = "legacy",
      stage = "working",
      task_order = { "T1" },
      tasks = { T1 = { id = "T1", status = "done" } },
    }, true)
    local loaded_leg = assert(state.load(rdir3))
    assert_true(type(loaded_leg.delivery_acceptances) == "table", "legacy state gets default delivery_acceptances table")
    assert_eq(loaded_leg.acceptance, nil, "legacy state acceptance defaults nil")
    assert_eq(delivery.is_acceptance_accepted(loaded_leg), false, "legacy state is_acceptance_accepted false")
    assert_eq(delivery.is_summary_failed_accepted(loaded_leg), false, "legacy state is_summary_failed_accepted false")
  end)

  -- 12. T5-R1-01: Missing acceptance baseline SHA blocks direct delivery; daemon recovers legacy summary-stage state; done+pushed remains idempotent
  test("delivery_gate: missing acceptance baseline blocks delivery even with cached summary and extra business commit, while daemon recovery re-establishes baseline", function()
    local tmp = H.tmpdir("wf-t5-r1-01")
    local fx = make_fixture(tmp, "nobase", { auto_push_back_on_complete = true })

    -- Commit a valid summary AND an extra business file, with st.acceptance = nil (legacy unpushed summary state)
    local sum_rel = util.join_path(fx.docs_dir, "03-summary.md")
    local sum_cache = util.join_path(fx.rdir, "03-summary.md")
    util.atomic_write(util.join_path(fx.clone_dir, sum_rel), "# Legacy Summary\n")
    util.atomic_write(sum_cache, "# Legacy Summary\n")
    util.atomic_write(util.join_path(fx.clone_dir, "src/extra_unverified.lua"), "return 'unverified'\n")
    assert(git.commit_files_in_clone(fx.clone_dir, { sum_rel, "src/extra_unverified.lua" }, "feat: unverified commit without acceptance"))

    fx.st.acceptance = nil
    fx.st.summary_path = sum_cache
    fx.st.stage = "summary"
    fx.st.pushed_back = nil
    assert_true(state.save(fx.rdir, fx.st))

    -- Direct check_post_acceptance_changes, delivery.check, menu filter, and wf push-back MUST all refuse
    local ok_post, post_err = delivery.check_post_acceptance_changes(fx.st)
    assert_eq(ok_post, false, "check_post_acceptance_changes rejects missing acceptance baseline")
    assert_true(tostring(post_err):find("branch_sha", 1, true) ~= nil, "error mentions missing branch_sha")

    local ok_del, reasons, detail = delivery.check(fx.cfg, fx.rdir, fx.st)
    assert_eq(ok_del, false, "delivery.check rejects missing st.acceptance even when test_cmd unconfigured")
    assert_true(detail.codes.acceptance_missing == true, "codes.acceptance_missing set")
    assert_true(detail.codes.post_acceptance_changes == true, "codes.post_acceptance_changes set")
    assert_eq(#delivery.list_pushable_runs(fx.cfg), 0, "menu excludes run missing acceptance baseline")

    local ok_pb, _, pb_err = run_main_cmd(fx.iso_repo, { cmd = "push-back", run_dir = fx.rdir, skip_prompt = true })
    assert_eq(ok_pb, false, "wf push-back refuses unpushed run without acceptance baseline")
    assert_true(pb_err:find("验收", 1, true) ~= nil, "push-back error explains missing acceptance baseline")
    assert_eq(origin_has_branch(fx.origin, fx.branch), false, "origin untouched")

    -- Daemon recovery on legacy summary state without st.acceptance automatically re-establishes acceptance baseline
    local spawned = stub_daemon_panes()
    local ctx = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_human, false, "daemon recovery does not crash or stall")
    assert_true(type(ctx.st.acceptance) == "table", "daemon established st.acceptance")
    assert_eq(ctx.st.acceptance.status, "not_configured", "recorded not_configured when no test_cmd")
    assert_eq(ctx.st.acceptance.branch_sha, git.ref_sha(fx.clone_dir, "refs/heads/" .. fx.branch), "recorded current branch_sha")
    assert_eq(ctx.st.stage, "summary", "entered summary cleanly after establishing baseline")
    assert_eq(#spawned, 1, "spawned fresh summary after baseline recovery")
    assert_eq(origin_has_branch(fx.origin, fx.branch), false, "did not push back before fresh summary completes")
    H.restore_stubs()

    -- Legacy already-done & already-pushed state without st.acceptance still stays idempotent on repeat push-back
    local tmp2 = H.tmpdir("wf-t5-r1-01-idem")
    local fx2 = make_fixture(tmp2, "nobaseidem", { auto_push_back_on_complete = false })
    assert(git.push_back_to_origin(fx2.clone_dir, fx2.branch))
    fx2.st.acceptance = nil
    fx2.st.stage = "done"
    fx2.st.pushed_back = true
    assert_true(state.save(fx2.rdir, fx2.st))
    local ok_rep, rep_res, rep_err = run_main_cmd(fx2.iso_repo, { cmd = "push-back", run_dir = fx2.rdir, skip_prompt = true })
    assert_true(ok_rep, "legacy done+pushed state repeat push-back remains idempotent: " .. tostring(rep_err))
    assert_eq(rep_res.already_pushed, true, "reports already_pushed")
  end)

  -- 13. T5-R1-02: Checked-out branch mismatch blocks acceptance & summary commit; push-back pins verified target_sha even if branch moves
  test("delivery_gate: checked-out branch mismatch stops acceptance and summary commit, and push-back pushes verified target_sha only", function()
    -- 13a: Wrong branch checked out before acceptance -> halts at acceptance_failed without running test_cmd
    local tmp1 = H.tmpdir("wf-t5-r1-02-branch")
    local fx1 = make_fixture(tmp1, "wrongbr", { auto_push_back_on_complete = true })
    local marker = util.join_path(tmp1, "test-ran.flag")
    util.atomic_write(util.join_path(fx1.info.cache_root, fx1.project, "project.toml"), string.format('test_cmd = "touch %s"\n', marker))
    assert_true(rex.exec({ "git", "checkout", "-b", "other-branch" }, { cwd = fx1.clone_dir }).ok, "checked out other-branch")

    local spawned1 = stub_daemon_panes()
    local ctx1 = { cfg = fx1.cfg, st = assert(state.load(fx1.rdir)), rdir = fx1.rdir }
    daemon.reconcile_once(ctx1)
    assert_eq(ctx1.st.waiting_human, true, "wrong checked-out branch halts acceptance")
    assert_eq(ctx1.st.waiting_kind, "acceptance_failed", "waiting_kind is acceptance_failed")
    assert_eq(ctx1.st.acceptance.status, "branch_error", "acceptance.status is branch_error")
    assert_eq(util.file_exists(marker), false, "test_cmd MUST NOT run on wrong branch")
    assert_eq(#spawned1, 0, "summary not spawned")

    -- accept must be refused for branch_error
    local ok_bad_acc = run_main_cmd(fx1.iso_repo, { cmd = "resolve", run_dir = fx1.rdir, action = "accept" })
    assert_eq(ok_bad_acc, false, "cannot accept branch_error without fixing checkout")

    -- Switch back to demand branch, retry -> acceptance passes & spawns summary
    assert_true(rex.exec({ "git", "checkout", fx1.branch }, { cwd = fx1.clone_dir }).ok, "switched back to demand branch")
    assert_true(run_main_cmd(fx1.iso_repo, { cmd = "resolve", run_dir = fx1.rdir, action = "retry" }), "retry ok")
    daemon.reconcile_once(ctx1)
    assert_eq(ctx1.st.acceptance.status, "passed", "acceptance passed on demand branch")
    assert_true(util.file_exists(marker), "test_cmd ran on demand branch")
    assert_eq(#spawned1, 1, "summary spawned")

    -- Switch to other-branch right before summary finishes -> handle_summary_done refuses to commit to wrong branch!
    assert_true(rex.exec({ "git", "checkout", "other-branch" }, { cwd = fx1.clone_dir }).ok, "switched to other-branch before summary done")
    finish_active_summary(ctx1, "# Summary on wrong branch\n")
    assert_eq(#spawned1, 2, "retried summary once on branch mismatch")
    finish_active_summary(ctx1, "# Summary on wrong branch\n")
    assert_eq(ctx1.st.waiting_kind, "summary_failed", "2nd branch mismatch stops at summary_failed")
    assert_eq(origin_has_branch(fx1.origin, fx1.branch), false, "not pushed on branch mismatch")
    local other_has_sum = git.show_file_at_ref(fx1.clone_dir, "other-branch", util.join_path(fx1.docs_dir, "03-summary.md"))
    assert_eq(other_has_sum, nil, "03-summary.md was NOT committed onto other-branch")
    H.restore_stubs()

    -- 13b: Branch moves AFTER delivery.check -> push_back_to_origin pushes verified target_sha only!
    local tmp2 = H.tmpdir("wf-t5-r1-02-move")
    local fx2 = make_fixture(tmp2, "brmove", { auto_push_back_on_complete = true })
    util.atomic_write(util.join_path(fx2.info.cache_root, fx2.project, "project.toml"), 'test_cmd = "echo ok"\n')

    local verified_sha = nil
    local unverified_sha = nil
    local pushed_args = nil
    stub_daemon_panes()
    local orig_push = git.push_back_to_origin
    H.stub(git, "push_back_to_origin", function(cdir, br, tsha, orig_repo)
      pushed_args = { clone_dir = cdir, branch = br, target_sha = tsha, origin_repo = orig_repo }
      -- Simulate concurrent unverified commit landing on demand branch AFTER delivery.check!
      util.atomic_write(util.join_path(cdir, "src/raced_after_check.lua"), "return 'unverified'\n")
      unverified_sha = assert(git.commit_files_in_clone(cdir, { "src/raced_after_check.lua" }, "feat: raced commit"))
      assert_true(unverified_sha ~= tsha, "branch moved ahead of verified target_sha")
      return orig_push(cdir, br, tsha, orig_repo)
    end)

    local ctx2 = { cfg = fx2.cfg, st = assert(state.load(fx2.rdir)), rdir = fx2.rdir }
    daemon.reconcile_once(ctx2)
    finish_active_summary(ctx2, "# Summary Before Race\n")
    assert_eq(ctx2.st.stage, "done", "auto push-back completed")
    assert_true(pushed_args ~= nil and type(pushed_args.target_sha) == "string" and #pushed_args.target_sha == 40, "push received verified 40-char target_sha")
    verified_sha = pushed_args.target_sha
    local origin_sha = git.ref_sha(fx2.origin, "refs/heads/" .. fx2.branch)
    assert_eq(origin_sha, verified_sha, "origin received EXACT verified target_sha")
    assert_true(origin_sha ~= unverified_sha, "origin did NOT receive unverified post-check commit")
    assert_eq(git.show_file_at_ref(fx2.origin, fx2.branch, "src/raced_after_check.lua"), nil, "raced file absent from origin branch")

    -- T5-R2-09: Repeat wf push-back on done+pushed_back run MUST remain idempotent even though clone moved ahead!
    H.restore_stubs()
    local ok_rep2, rep2_res, rep2_err = run_main_cmd(fx2.iso_repo, { cmd = "push-back", run_dir = fx2.rdir, skip_prompt = true })
    assert_true(ok_rep2, "repeat push-back on done+pushed run succeeds despite subsequent clone commit: " .. tostring(rep2_err))
    assert_eq(rep2_res.ok, true, "repeat push-back ok")
    assert_eq(rep2_res.already_pushed, true, "repeat push-back reports already_pushed")
    assert_eq(rep2_res.pushed_sha, verified_sha, "repeat push-back reports recorded pushed_sha")
    assert_eq(git.ref_sha(fx2.origin, "refs/heads/" .. fx2.branch), verified_sha, "origin SHA remains unchanged verified_sha")
    assert_eq(git.show_file_at_ref(fx2.origin, fx2.branch, "src/raced_after_check.lua"), nil, "raced file still absent from origin")
  end)

  -- 14. T5-R1-03: Post-acceptance non-docs commit later reverted (zero net diff) is STILL rejected
  test("delivery_gate: post-acceptance non-docs commit followed by revert (empty net diff) is rejected for manual and auto delivery", function()
    local tmp = H.tmpdir("wf-t5-r1-03")
    local fx = make_fixture(tmp, "reverted", { auto_push_back_on_complete = true })

    local acc_sha = git.ref_sha(fx.clone_dir, "refs/heads/" .. fx.branch)
    local sum_rel = util.join_path(fx.docs_dir, "03-summary.md")
    local sum_cache = util.join_path(fx.rdir, "03-summary.md")
    util.atomic_write(util.join_path(fx.clone_dir, sum_rel), "# Summary\n")
    util.atomic_write(sum_cache, "# Summary\n")
    assert(git.commit_files_in_clone(fx.clone_dir, { sum_rel }, "docs: add summary"))

    -- Commit a non-docs file, then immediately remove/revert it in a second commit -> net diff is empty!
    local sneaky_abs = util.join_path(fx.clone_dir, "src/sneaky_reverted.lua")
    util.atomic_write(sneaky_abs, "return 'sneaky'\n")
    assert(git.commit_files_in_clone(fx.clone_dir, { "src/sneaky_reverted.lua" }, "feat: sneaky business edit"))
    os.remove(sneaky_abs)
    assert_true(rex.exec({ "git", "add", "-A" }, { cwd = fx.clone_dir }).ok)
    assert_true(rex.exec({ "git", "commit", "-m", "revert: undo sneaky business edit" }, { cwd = fx.clone_dir }).ok)

    -- Confirm endpoint diff alone does NOT contain src/sneaky_reverted.lua
    local raw_diff = rex.exec({ "git", "diff", "--name-only", acc_sha, fx.branch }, { cwd = fx.clone_dir }).stdout
    assert_eq(raw_diff:find("src/sneaky_reverted.lua", 1, true), nil, "endpoint net diff has no sneaky file")

    -- But changed_files_between MUST report it via commit history scan!
    local cur_sha = git.ref_sha(fx.clone_dir, "refs/heads/" .. fx.branch)
    local chg = assert(git.changed_files_between(fx.clone_dir, acc_sha, cur_sha))
    assert_eq(chg.ancestor, true, "still ancestor")
    assert_true(util.contains(chg.files, "src/sneaky_reverted.lua"), "changed_files_between catches reverted commit")

    fx.st.acceptance = { status = "passed", ok = true, configured = true, cmd = "echo ok", exit_code = 0, branch_sha = acc_sha, at = util.now_iso() }
    fx.st.summary_path = sum_cache
    fx.st.stage = "summary"
    assert_true(state.save(fx.rdir, fx.st))

    -- Manual wf push-back blocked
    local ok_pb, _, pb_err = run_main_cmd(fx.iso_repo, { cmd = "push-back", run_dir = fx.rdir, skip_prompt = true })
    assert_eq(ok_pb, false, "manual push-back blocked for reverted non-docs commit")
    assert_true(pb_err:find("src/sneaky_reverted.lua", 1, true) ~= nil, "error names reverted file")
    assert_eq(origin_has_branch(fx.origin, fx.branch), false, "origin untouched")

    -- Automatic daemon delivery blocked
    stub_daemon_panes()
    local ctx = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_human, true, "daemon blocked automatic delivery")
    assert_eq(ctx.st.waiting_kind, "delivery_blocked", "daemon sets delivery_blocked")
    assert_eq(origin_has_branch(fx.origin, fx.branch), false, "origin still untouched")

    -- Also verify merge commit in acc_sha..cur_sha whose non-docs file is reverted in the merge is caught
    local tmp_m = H.tmpdir("wf-t5-r1-03-merge")
    local fx_m = make_fixture(tmp_m, "revmerge", { auto_push_back_on_complete = false })
    local acc_m = git.ref_sha(fx_m.clone_dir, "refs/heads/" .. fx_m.branch)
    assert_true(rex.exec({ "git", "checkout", "-b", "side-topic", acc_m }, { cwd = fx_m.clone_dir }).ok)
    util.atomic_write(util.join_path(fx_m.clone_dir, "src/merged_non_docs.lua"), "return 1\n")
    assert(git.commit_files_in_clone(fx_m.clone_dir, { "src/merged_non_docs.lua" }, "feat: side non-docs"))
    assert_true(rex.exec({ "git", "checkout", fx_m.branch }, { cwd = fx_m.clone_dir }).ok)
    assert_true(rex.exec({ "git", "merge", "--no-ff", "--no-commit", "side-topic" }, { cwd = fx_m.clone_dir }).ok)
    assert_true(rex.exec({ "git", "rm", "-f", "src/merged_non_docs.lua" }, { cwd = fx_m.clone_dir }).ok)
    assert_true(rex.exec({ "git", "commit", "-m", "merge side-topic without keeping file" }, { cwd = fx_m.clone_dir }).ok)
    local cur_m = git.ref_sha(fx_m.clone_dir, "refs/heads/" .. fx_m.branch)
    local chg_m = assert(git.changed_files_between(fx_m.clone_dir, acc_m, cur_m))
    assert_eq(chg_m.ancestor, true, "merge keeps ancestry")
    assert_true(util.contains(chg_m.files, "src/merged_non_docs.lua"), "changed_files_between catches non-docs file inside merge commit")
  end)

  -- 15. T5-R1-04: Cached 03-summary.md present, but branch target commit deleted or emptied docs_dir/03-summary.md -> rejected!
  test("delivery_gate: rejects delivery when branch 03-summary.md is deleted or emptied despite valid cached summary", function()
    local tmp = H.tmpdir("wf-t5-r1-04")
    local fx = make_fixture(tmp, "branchsum", { auto_push_back_on_complete = true })

    local acc_sha = git.ref_sha(fx.clone_dir, "refs/heads/" .. fx.branch)
    local sum_rel = util.join_path(fx.docs_dir, "03-summary.md")
    local sum_abs = util.join_path(fx.clone_dir, sum_rel)
    local sum_cache = util.join_path(fx.rdir, "03-summary.md")
    util.atomic_write(sum_abs, "# Valid Summary\n")
    util.atomic_write(sum_cache, "# Valid Summary\n")
    assert(git.commit_files_in_clone(fx.clone_dir, { sum_rel }, "docs: add summary"))

    fx.st.acceptance = { status = "passed", ok = true, configured = true, cmd = "echo ok", exit_code = 0, branch_sha = acc_sha, at = util.now_iso() }
    fx.st.summary_path = sum_cache
    fx.st.stage = "summary"
    assert_true(state.save(fx.rdir, fx.st))

    -- Initially deliverable
    local ok0 = delivery.check(fx.cfg, fx.rdir, fx.st)
    assert_true(ok0, "deliverable while branch 03-summary.md is valid")

    -- Case A: docs-only commit empties 03-summary.md on demand branch (cache still valid!)
    util.atomic_write(sum_abs, "   \n\t\n")
    assert(git.commit_files_in_clone(fx.clone_dir, { sum_rel }, "docs: accidentally empty summary"))
    local ok_emp, emp_reasons, emp_detail = delivery.check(fx.cfg, fx.rdir, fx.st)
    assert_eq(ok_emp, false, "empty branch 03-summary.md rejected despite valid cache")
    assert_true(emp_detail.codes.summary_missing == true, "sets summary_missing code")
    assert_true(table.concat(emp_reasons, " "):find("03-summary.md", 1, true) ~= nil, "reason names 03-summary.md")

    -- Case B: docs-only commit deletes 03-summary.md on demand branch (cache still valid!)
    os.remove(sum_abs)
    assert_true(rex.exec({ "git", "add", "-A" }, { cwd = fx.clone_dir }).ok)
    assert_true(rex.exec({ "git", "commit", "-m", "docs: remove summary" }, { cwd = fx.clone_dir }).ok)

    local ok_pb, _, pb_err = run_main_cmd(fx.iso_repo, { cmd = "push-back", run_dir = fx.rdir, skip_prompt = true })
    assert_eq(ok_pb, false, "wf push-back refuses when branch 03-summary.md was deleted")
    assert_true(pb_err:find("03-summary.md", 1, true) ~= nil, "push-back error names 03-summary.md")
    assert_eq(#delivery.list_pushable_runs(fx.cfg), 0, "menu excludes run with deleted branch summary")

    stub_daemon_panes()
    local ctx = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_human, true, "daemon halts when branch summary deleted")
    assert_eq(ctx.st.waiting_kind, "summary_failed", "daemon sets summary_failed gate")
    assert_eq(origin_has_branch(fx.origin, fx.branch), false, "origin untouched")
  end)

  -- 16. T5-R1-05: Failing pre-commit hook printing "nothing to commit" MUST fail commit and halt at summary_failed
  test("delivery_gate: pre-commit hook exiting non-zero with 'nothing to commit' fails commit_files_in_clone and halts at summary_failed", function()
    local tmp = H.tmpdir("wf-t5-r1-05")
    local fx = make_fixture(tmp, "hookmsg", { auto_push_back_on_complete = true })
    local hook_path = util.join_path(fx.clone_dir, ".git", "hooks", "pre-commit")
    util.atomic_write(hook_path, "#!/bin/sh\necho 'nothing to commit (simulated hook failure)' >&2\nexit 1\n")
    rex.exec({ "chmod", "+x", hook_path })

    -- Direct git.commit_files_in_clone must fail (NOT treat as empty success!)
    local probe_rel = util.join_path(fx.docs_dir, "probe.md")
    util.atomic_write(util.join_path(fx.clone_dir, probe_rel), "new content\n")
    local csha, cerr = git.commit_files_in_clone(fx.clone_dir, { probe_rel }, "test hook")
    assert_eq(csha, nil, "commit_files_in_clone MUST return nil on failing hook even if output says 'nothing to commit'")
    assert_true(tostring(cerr):find("git commit failed", 1, true) ~= nil, "returns git commit failed error")
    -- Clean staged probe before daemon test
    rex.exec({ "git", "reset", "--hard", "HEAD" }, { cwd = fx.clone_dir })
    os.remove(util.join_path(fx.clone_dir, probe_rel))

    -- End-to-end via daemon: retries once then stops at summary_failed without pushing
    local spawned = stub_daemon_panes()
    local ctx = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
    daemon.reconcile_once(ctx)
    finish_active_summary(ctx, "# Summary Blocked By Tricky Hook\n")
    assert_eq(#spawned, 2, "retried once on tricky hook failure")
    finish_active_summary(ctx, "# Summary Blocked By Tricky Hook\n")
    assert_eq(ctx.st.waiting_human, true, "halted after 2nd tricky hook failure")
    assert_eq(ctx.st.waiting_kind, "summary_failed", "stopped at summary_failed")
    assert_eq(ctx.st.summary_path, nil, "summary_path stays nil")
    assert_eq(origin_has_branch(fx.origin, fx.branch), false, "NOT pushed back")
  end)

  -- 17. T5-R1-06: Pre-push save failure aborts push; post-push save failure / crash recovers to done on restart without duplicate git push
  test("delivery_gate: pre-push save failure prevents push and post-push save failure recovers on restart without duplicate push", function()
    -- 17a: Pre-push state.save failure prevents git push entirely
    local tmp1 = H.tmpdir("wf-t5-r1-06-pre")
    local fx1 = make_fixture(tmp1, "savepre", { auto_push_back_on_complete = true })
    util.atomic_write(util.join_path(fx1.info.cache_root, fx1.project, "project.toml"), 'test_cmd = "echo ok"\n')
    stub_daemon_panes()
    local push_calls1 = 0
    local orig_push1 = git.push_back_to_origin
    H.stub(git, "push_back_to_origin", function(...)
      push_calls1 = push_calls1 + 1
      return orig_push1(...)
    end)

    local ctx1 = { cfg = fx1.cfg, st = assert(state.load(fx1.rdir)), rdir = fx1.rdir }
    daemon.reconcile_once(ctx1)
    local orig_save1 = state.save
    H.stub(state, "save", function(rdir, st, opts)
      if st and st.pending_push_sha ~= nil then
        return nil, "simulated disk full before push"
      end
      return orig_save1(rdir, st, opts)
    end)
    finish_active_summary(ctx1, "# Summary Pre-Push Save Fail\n")
    assert_eq(push_calls1, 0, "git push MUST NOT run when pre-push state.save fails")
    assert_eq(origin_has_branch(fx1.origin, fx1.branch), false, "origin untouched")
    H.restore_stubs()

    -- 17b: Post-push state.save failure (simulated crash right after push) -> restart recovers to done with ZERO extra pushes!
    local tmp2 = H.tmpdir("wf-t5-r1-06-post")
    local fx2 = make_fixture(tmp2, "savepost", { auto_push_back_on_complete = true })
    util.atomic_write(util.join_path(fx2.info.cache_root, fx2.project, "project.toml"), 'test_cmd = "echo ok"\n')
    stub_daemon_panes()
    local push_calls2 = 0
    local orig_push2 = git.push_back_to_origin
    H.stub(git, "push_back_to_origin", function(...)
      push_calls2 = push_calls2 + 1
      return orig_push2(...)
    end)

    local ctx2 = { cfg = fx2.cfg, st = assert(state.load(fx2.rdir)), rdir = fx2.rdir }
    daemon.reconcile_once(ctx2)
    local orig_save2 = state.save
    local fail_post_save = true
    local post_save_attempts = 0
    H.stub(state, "save", function(rdir, st, opts)
      if fail_post_save and st and st.stage == "done" and st.pushed_back == true then
        post_save_attempts = post_save_attempts + 1
        return nil, "simulated crash before persisting done"
      end
      return orig_save2(rdir, st, opts)
    end)
    finish_active_summary(ctx2, "# Summary Post-Push Crash\n")
    assert_true(post_save_attempts >= 1, "simulated post-push save failure triggered")
    assert_eq(push_calls2, 1, "git push executed exactly once")
    assert_true(origin_has_branch(fx2.origin, fx2.branch), "branch landed on origin")

    -- Verify disk state still shows stage=summary & pending_push_sha set (as if process died)
    local disk_mid = assert(state.load(fx2.rdir))
    assert_eq(disk_mid.stage, "summary", "disk still summary before restart")
    assert_eq(disk_mid.pushed_back, nil, "disk pushed_back not yet persisted")
    assert_true(type(disk_mid.pending_push_sha) == "string" and #disk_mid.pending_push_sha == 40, "disk persisted pending_push_sha before push")

    -- Simulate daemon restart (restore real state.save, keep push spy!)
    fail_post_save = false
    H.stub(state, "save", orig_save2)
    local restarted = { cfg = fx2.cfg, st = assert(state.load(fx2.rdir)), rdir = fx2.rdir }
    daemon.reconcile_once(restarted)
    assert_eq(restarted.st.stage, "done", "restarted daemon reconciled to done")
    assert_eq(restarted.st.pushed_back, true, "restarted daemon set pushed_back=true")
    assert_eq(restarted.st.pending_push_sha, nil, "pending_push_sha cleared after recovery")
    assert_eq(push_calls2, 1, "ZERO duplicate git push on restart!")
    local disk_after = assert(state.load(fx2.rdir))
    assert_eq(disk_after.stage, "done", "done persisted cleanly on disk after restart")
    assert_eq(disk_after.pushed_back, true, "pushed_back persisted on disk")
  end)

  -- 18. T5-R1-08: partial_delivery and nothing_delivered support retry to restore skipped tasks and resume dispatch
  test("delivery_gate: partial_delivery and nothing_delivered retry restores skipped tasks (preserving dirty worktree) and resumes dispatch", function()
    -- 18a: partial_delivery with T1 done, T2 skipped (had round=3 + dirty worktree), T3 skipped (depends on T2, round=0)
    local tmp1 = H.tmpdir("wf-t5-r1-08-partial")
    local fx1 = make_fixture(tmp1, "retrypar", { auto_push_back_on_complete = true, max_rounds = 3 }, {
      { id = "T1", title = "Done", description = "d1", complexity = "simple", depends_on = {}, owns = { "a.lua" }, test_points = { "ok" }, accept_cmd = "true", status = "done", round = 1 },
      { id = "T2", title = "Skipped dirty", description = "d2", complexity = "simple", depends_on = { "T1" }, owns = { "b.lua" }, test_points = { "ok" }, accept_cmd = "true", status = "skipped", round = 3 },
      { id = "T3", title = "Skipped fresh", description = "d3", complexity = "simple", depends_on = { "T2" }, owns = { "c.lua" }, test_points = { "ok" }, accept_cmd = "true", status = "skipped", round = 0 },
    })

    -- Create an existing dirty worktree for T2 as if it had run earlier before being skipped
    local wt2_dir = fx1.clone_dir .. ".worktrees/1"
    local wt2 = assert(git.ensure_worktree(fx1.clone_dir, wt2_dir, fx1.branch .. "-T2", fx1.branch))
    util.atomic_write(util.join_path(wt2.worktree_dir, "b.lua"), "-- dirty wip\n")
    fx1.st.tasks.T2.worktree_slot = 1
    fx1.st.tasks.T2.worktree_dir = wt2.worktree_dir
    fx1.st.tasks.T2.task_branch = wt2.branch
    fx1.st.tasks.T2.base_sha = wt2.base_sha
    assert_true(state.save(fx1.rdir, fx1.st))

    local spawned1 = stub_daemon_panes()
    local ctx1 = { cfg = fx1.cfg, st = assert(state.load(fx1.rdir)), rdir = fx1.rdir }
    daemon.reconcile_once(ctx1)
    assert_eq(ctx1.st.waiting_kind, "partial_delivery", "stopped at partial_delivery")
    assert_true(util.contains(ctx1.st.waiting_options, "retry"), "partial_delivery offers retry")

    -- Retrying T3 alone without its skipped dependency T2 MUST fail dependency closure check
    local ok_bad_sub, _, bad_sub_err = run_main_cmd(fx1.iso_repo, { cmd = "resolve", run_dir = fx1.rdir, action = "retry", tasks = "T3" })
    assert_eq(ok_bad_sub, false, "non-closed retry subset rejected")
    assert_true(bad_sub_err:find("T2", 1, true) ~= nil, "error names missing skipped dependency T2")

    -- Retrying default (all skipped tasks) succeeds, preserves T2 worktree with round>=1 and < max_rounds, keeps T3 at round=0
    local ok_ret1, ret1_res, ret1_err = run_main_cmd(fx1.iso_repo, { cmd = "resolve", run_dir = fx1.rdir, action = "retry" })
    assert_true(ok_ret1, "partial_delivery retry succeeded: " .. tostring(ret1_err))
    assert_eq(#ret1_res.retried_tasks, 2, "restored both T2 and T3")
    local st_after1 = assert(state.load(fx1.rdir))
    assert_eq(st_after1.stage, "working", "stage reset to working")
    assert_eq(st_after1.waiting_human, false, "waiting cleared")
    assert_eq(st_after1.tasks.T2.status, "pending", "T2 restored to pending")
    assert_true(st_after1.tasks.T2.round >= 1 and st_after1.tasks.T2.round < 3, "T2 round kept >=1 and < max_rounds")
    assert_eq(st_after1.tasks.T3.status, "pending", "T3 restored to pending")
    assert_eq(st_after1.tasks.T3.round, 0, "T3 never-run task stays at round=0")

    -- Next daemon reconcile_once merges control update and dispatches T2 in its preserved dirty worktree (NO dirty-worktree error!)
    daemon.reconcile_once(ctx1)
    assert_eq(ctx1.st.waiting_human, false, "no error gate when dispatching T2 in preserved dirty worktree")
    assert_eq(ctx1.st.tasks.T2.status, "working", "T2 actively dispatched")
    assert_eq(ctx1.st.tasks.T2.worktree_dir, wt2.worktree_dir, "T2 kept existing worktree")
    assert_eq(util.read_file(util.join_path(wt2.worktree_dir, "b.lua")), "-- dirty wip\n", "dirty WIP preserved")
    assert_eq(#spawned1, 1, "spawned worker pane for T2")
    H.restore_stubs()

    -- 18b: nothing_delivered -> retry restores skipped tasks and dispatches T1 starting at round 1
    local tmp2 = H.tmpdir("wf-t5-r1-08-nothing")
    local fx2 = make_fixture(tmp2, "retrynoth", { auto_push_back_on_complete = true }, {
      { id = "T1", title = "Skip 1", description = "d1", complexity = "simple", depends_on = {}, owns = { "a.lua" }, test_points = { "ok" }, accept_cmd = "true", status = "skipped", round = 0 },
      { id = "T2", title = "Skip 2", description = "d2", complexity = "simple", depends_on = { "T1" }, owns = { "b.lua" }, test_points = { "ok" }, accept_cmd = "true", status = "skipped", round = 0 },
    })
    local spawned2 = stub_daemon_panes()
    local ctx2 = { cfg = fx2.cfg, st = assert(state.load(fx2.rdir)), rdir = fx2.rdir }
    daemon.reconcile_once(ctx2)
    assert_eq(ctx2.st.waiting_kind, "nothing_delivered", "stopped at nothing_delivered")
    assert_true(util.contains(ctx2.st.waiting_options, "retry"), "nothing_delivered offers retry")
    assert_eq(util.contains(ctx2.st.waiting_options, "accept"), false, "nothing_delivered still disallows accept")

    local ok_ret2, ret2_res, ret2_err = run_main_cmd(fx2.iso_repo, { cmd = "resolve", run_dir = fx2.rdir, action = "retry" })
    assert_true(ok_ret2, "nothing_delivered retry succeeded: " .. tostring(ret2_err))
    assert_eq(#ret2_res.retried_tasks, 2, "restored T1 and T2")

    daemon.reconcile_once(ctx2)
    assert_eq(ctx2.st.waiting_human, false, "nothing_delivered resumed cleanly")
    assert_eq(ctx2.st.tasks.T1.status, "working", "T1 dispatched")
    assert_eq(ctx2.st.tasks.T1.round, 1, "T1 started at round 1")
    assert_eq(ctx2.st.tasks.T2.status, "pending", "T2 waiting for T1 dependency")
    assert_eq(#spawned2, 1, "spawned worker pane for T1")
  end)

  -- 19. T5-R2-01: Restart before summary archive + post-acceptance non-docs commit blocks at delivery_blocked without overwriting baseline
  test("delivery_gate: restart before summary archive with post-acceptance non-docs commit blocks at delivery_blocked without overwriting baseline", function()
    local tmp = H.tmpdir("wf-t5-r2-01")
    -- No project.toml / no test_cmd configured + auto_push_back_on_complete=true
    local fx = make_fixture(tmp, "r201", { auto_push_back_on_complete = true })

    local spawned = stub_daemon_panes()
    local ctx1 = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
    daemon.reconcile_once(ctx1)
    assert_eq(ctx1.st.stage, "summary", "entered summary stage")
    assert_eq(#spawned, 1, "spawned summary agent")
    local orig_acc_sha = ctx1.st.acceptance and ctx1.st.acceptance.branch_sha
    assert_true(delivery.is_full_commit_sha(orig_acc_sha), "recorded initial fixed acceptance baseline SHA")
    assert_eq(ctx1.st.acceptance.status, "not_configured", "recorded not_configured")

    -- Simulate daemon crash BEFORE summary finishes/archives (active_runs gone, summary_path still nil)
    ctx1.st.active_runs = {}
    ctx1.st.summary_path = nil
    assert_true(state.save(fx.rdir, ctx1.st))

    -- Land a new non-docs business commit on the demand branch before daemon restarts
    util.atomic_write(util.join_path(fx.clone_dir, "src/post_acc_unverified.lua"), "return 'sneaky'\n")
    local new_sha = assert(git.commit_files_in_clone(fx.clone_dir, { "src/post_acc_unverified.lua" }, "feat: unverified post-acc commit"))
    assert_true(new_sha ~= orig_acc_sha, "demand branch moved past baseline")

    -- Daemon restarts: MUST NOT silently re-run acceptance or overwrite baseline SHA!
    local ctx2 = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
    daemon.reconcile_once(ctx2)
    assert_eq(ctx2.st.waiting_human, true, "restarted daemon halted at gate")
    assert_eq(ctx2.st.waiting_kind, "delivery_blocked", "halted at delivery_blocked")
    assert_eq(ctx2.st.acceptance.branch_sha, orig_acc_sha, "original acceptance baseline SHA preserved intact")
    assert_eq(#spawned, 1, "did NOT spawn new summary on unverified commit")
    assert_eq(origin_has_branch(fx.origin, fx.branch), false, "did NOT auto-push unverified commit")

    -- Only explicit user retry clears baseline and establishes the new baseline
    assert_true(run_main_cmd(fx.iso_repo, { cmd = "resolve", run_dir = fx.rdir, action = "retry" }), "explicit retry ok")
    local ctx3 = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
    daemon.reconcile_once(ctx3)
    assert_eq(ctx3.st.waiting_human, false, "resumed after explicit retry")
    assert_eq(ctx3.st.acceptance.branch_sha, new_sha, "explicit retry established new baseline SHA")
    assert_eq(#spawned, 2, "spawned fresh summary after explicit retry")
  end)

  -- 20. T5-R2-02: Control-state race (freeze / abort) injected between delivery.check and pre-push save cancels auto and manual push-back
  test("delivery_gate: concurrent freeze or abort injected between delivery.check and pre-push save cancels auto and manual push-back", function()
    -- 20a: Auto push-back path with concurrent freeze injected right before pre-push state.save
    local tmp1 = H.tmpdir("wf-t5-r2-02-auto-freeze")
    local fx1 = make_fixture(tmp1, "r202af", { auto_push_back_on_complete = true })
    util.atomic_write(util.join_path(fx1.info.cache_root, fx1.project, "project.toml"), 'test_cmd = "echo ok"\n')

    stub_daemon_panes()
    local push_calls1 = 0
    local orig_push1 = git.push_back_to_origin
    H.stub(git, "push_back_to_origin", function(...)
      push_calls1 = push_calls1 + 1
      return orig_push1(...)
    end)

    local ctx1 = { cfg = fx1.cfg, st = assert(state.load(fx1.rdir)), rdir = fx1.rdir }
    daemon.reconcile_once(ctx1)

    local orig_save1 = state.save
    local injected1 = false
    H.stub(state, "save", function(rdir, st_arg, opts)
      if not injected1 and type(st_arg) == "table" and st_arg.pending_push_sha ~= nil then
        injected1 = true
        -- Simulate user freezing dispatch on disk right after delivery.check passed
        local disk_st = assert(state.load(rdir))
        disk_st.freeze_dispatch = true
        disk_st.freeze_reason = "CR-race freeze"
        state.set_waiting(disk_st, "spec_change", "CR-race freeze", { "unfreeze", "abort" }, nil)
        assert_true(orig_save1(rdir, disk_st, { is_control = true }))
      end
      return orig_save1(rdir, st_arg, opts)
    end)

    finish_active_summary(ctx1, "# Auto Summary Race Freeze\n")
    assert_true(injected1, "race freeze was injected before pre-push save")
    assert_eq(push_calls1, 0, "auto push-back cancelled after concurrent freeze")
    assert_eq(origin_has_branch(fx1.origin, fx1.branch), false, "origin untouched on freeze race")
    local disk1 = assert(state.load(fx1.rdir))
    assert_eq(disk1.freeze_dispatch, true, "freeze_dispatch preserved on disk")
    assert_eq(disk1.pushed_back, nil, "not marked pushed_back")
    assert_eq(disk1.pending_push_sha, nil, "pending_push_sha not persisted")
    H.restore_stubs()

    -- 20b: Auto push-back path with concurrent abort injected right before pre-push state.save
    local tmp2 = H.tmpdir("wf-t5-r2-02-auto-abort")
    local fx2 = make_fixture(tmp2, "r202aa", { auto_push_back_on_complete = true })
    util.atomic_write(util.join_path(fx2.info.cache_root, fx2.project, "project.toml"), 'test_cmd = "echo ok"\n')

    stub_daemon_panes()
    local push_calls2 = 0
    local orig_push2 = git.push_back_to_origin
    H.stub(git, "push_back_to_origin", function(...)
      push_calls2 = push_calls2 + 1
      return orig_push2(...)
    end)

    local ctx2 = { cfg = fx2.cfg, st = assert(state.load(fx2.rdir)), rdir = fx2.rdir }
    daemon.reconcile_once(ctx2)

    local orig_save2 = state.save
    local injected2 = false
    H.stub(state, "save", function(rdir, st_arg, opts)
      if not injected2 and type(st_arg) == "table" and st_arg.pending_push_sha ~= nil then
        injected2 = true
        local disk_st = assert(state.load(rdir))
        disk_st.stage = "aborted"
        state.clear_waiting(disk_st)
        assert_true(orig_save2(rdir, disk_st, { is_control = true }))
      end
      return orig_save2(rdir, st_arg, opts)
    end)

    finish_active_summary(ctx2, "# Auto Summary Race Abort\n")
    assert_true(injected2, "race abort was injected before pre-push save")
    assert_eq(push_calls2, 0, "auto push-back cancelled after concurrent abort")
    assert_eq(origin_has_branch(fx2.origin, fx2.branch), false, "origin untouched on abort race")
    local disk2 = assert(state.load(fx2.rdir))
    assert_eq(disk2.stage, "aborted", "aborted stage preserved on disk")
    assert_eq(disk2.pushed_back, nil, "not marked pushed_back")
    assert_eq(disk2.pending_push_sha, nil, "pending_push_sha not persisted")
    H.restore_stubs()

    -- 20c: Manual wf push-back path with concurrent freeze injected between delivery.check and pre-push save_control
    local tmp3 = H.tmpdir("wf-t5-r2-02-manual")
    local fx3 = make_fixture(tmp3, "r202man", { auto_push_back_on_complete = false })
    local acc_sha3 = git.ref_sha(fx3.clone_dir, "refs/heads/" .. fx3.branch)
    local sum_rel3 = util.join_path(fx3.docs_dir, "03-summary.md")
    local sum_cache3 = util.join_path(fx3.rdir, "03-summary.md")
    util.atomic_write(util.join_path(fx3.clone_dir, sum_rel3), "# Manual Race Summary\n\n未配置全量测试。\n")
    util.atomic_write(sum_cache3, "# Manual Race Summary\n\n未配置全量测试。\n")
    assert(git.commit_files_in_clone(fx3.clone_dir, { sum_rel3 }, "docs: add summary"))
    fx3.st.acceptance = { status = "not_configured", ok = true, configured = false, branch_sha = acc_sha3, at = util.now_iso() }
    fx3.st.summary_path = sum_cache3
    fx3.st.stage = "summary"
    assert_true(state.save(fx3.rdir, fx3.st))

    local push_calls3 = 0
    local orig_push3 = git.push_back_to_origin
    H.stub(git, "push_back_to_origin", function(...)
      push_calls3 = push_calls3 + 1
      return orig_push3(...)
    end)
    local orig_save3 = state.save
    local injected3 = false
    H.stub(state, "save", function(rdir, st_arg, opts)
      if not injected3 and type(st_arg) == "table" and st_arg.pending_push_sha ~= nil then
        injected3 = true
        -- Simulate concurrent freeze arriving on disk right before manual push-back persists pending_push_sha
        local disk_st = assert(state.load(rdir))
        disk_st.freeze_dispatch = true
        disk_st.freeze_reason = "concurrent user freeze"
        assert_true(orig_save3(rdir, disk_st, { is_control = true }))
      end
      return orig_save3(rdir, st_arg, opts)
    end)

    local ok_man, _, err_man = run_main_in_process(fx3.iso_repo, {
      cmd = "push-back",
      run_dir = fx3.rdir,
      skip_prompt = true,
    })
    assert_true(injected3, "manual race freeze was injected")
    assert_eq(ok_man, false, "manual wf push-back refused on concurrent control_seq change")
    assert_true(err_man:find("control_seq", 1, true) ~= nil or err_man:find("concurrent", 1, true) ~= nil, "error explains concurrent change")
    assert_eq(push_calls3, 0, "manual git push cancelled")
    assert_eq(origin_has_branch(fx3.origin, fx3.branch), false, "origin untouched")
    local disk3 = assert(state.load(fx3.rdir))
    assert_eq(disk3.freeze_dispatch, true, "concurrent freeze NOT clobbered by manual push-back")
    assert_eq(disk3.pending_push_sha, nil, "pending_push_sha not written")
    assert_eq(disk3.stage, "summary", "stage not mutated to done")
  end)

  -- 21. T5-R2-03: Uncommitted non-docs edits in clone block acceptance before test_cmd runs; commit_files_in_clone restricts commit to rel_paths
  test("delivery_gate: uncommitted non-docs changes in clone block acceptance before test_cmd runs, and commit_files_in_clone only commits rel_paths", function()
    local tmp = H.tmpdir("wf-t5-r2-03")
    local fx = make_fixture(tmp, "r203", { auto_push_back_on_complete = true })

    -- Commit a broken business file on demand branch so committed code fails test_cmd
    local app_abs = util.join_path(fx.clone_dir, "src/app.lua")
    util.atomic_write(app_abs, "return 'broken'\n")
    assert(git.commit_files_in_clone(fx.clone_dir, { "src/app.lua" }, "feat: broken committed app"))

    local marker = util.join_path(tmp, "acc-ran.flag")
    local ptoml = util.join_path(fx.info.cache_root, fx.project, "project.toml")
    util.atomic_write(ptoml, string.format('test_cmd = "touch %s && grep -q fixed src/app.lua"\n', marker))

    -- Place an UNCOMMITTED business fix in clone working tree that would make test_cmd pass!
    util.atomic_write(app_abs, "return 'fixed'\n")

    local spawned = stub_daemon_panes()
    local ctx = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_human, true, "uncommitted business edit halts acceptance")
    assert_eq(ctx.st.waiting_kind, "acceptance_failed", "waiting_kind is acceptance_failed")
    assert_eq(ctx.st.acceptance.status, "branch_error", "acceptance.status is branch_error")
    assert_eq(util.contains(ctx.st.waiting_options, "accept"), false, "branch_error disallows accept")
    assert_eq(util.file_exists(marker), false, "test_cmd MUST NOT run on dirty clone")
    assert_eq(#spawned, 0, "summary not spawned")
    assert_eq(origin_has_branch(fx.origin, fx.branch), false, "origin untouched")

    -- Revert dirty business edit, add a legitimate uncommitted docs_dir file -> acceptance proceeds and runs real committed code (which fails!)
    assert_true(rex.exec({ "git", "checkout", "--", "src/app.lua" }, { cwd = fx.clone_dir }).ok)
    util.atomic_write(util.join_path(fx.clone_dir, fx.docs_dir, "01-spec.md"), "# Updated Spec\n")
    assert_true(run_main_cmd(fx.iso_repo, { cmd = "resolve", run_dir = fx.rdir, action = "retry" }), "retry ok")
    local ctx2 = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
    daemon.reconcile_once(ctx2)
    assert_true(util.file_exists(marker), "test_cmd ran when only docs_dir was dirty")
    assert_eq(ctx2.st.acceptance.status, "failed", "committed broken app rightly fails acceptance")
    assert_eq(ctx2.st.waiting_kind, "acceptance_failed", "halted at acceptance_failed")

    -- Also verify commit_files_in_clone ONLY commits rel_paths and does NOT sweep in previously staged unrelated files
    local unrelated_abs = util.join_path(fx.clone_dir, "src/unrelated_staged.lua")
    util.atomic_write(unrelated_abs, "return 'do-not-commit'\n")
    assert_true(rex.exec({ "git", "add", "src/unrelated_staged.lua" }, { cwd = fx.clone_dir }).ok)

    local sum_rel = util.join_path(fx.docs_dir, "03-summary.md")
    util.atomic_write(util.join_path(fx.clone_dir, sum_rel), "# Isolated Summary Commit\n")
    local csha, cerr = git.commit_files_in_clone(fx.clone_dir, { sum_rel }, "docs: add isolated summary")
    assert_true(csha ~= nil, "commit_files_in_clone succeeded: " .. tostring(cerr))
    assert_true(git.show_file_at_ref(fx.clone_dir, csha, sum_rel) ~= nil, "summary committed")
    assert_eq(git.show_file_at_ref(fx.clone_dir, csha, "src/unrelated_staged.lua"), nil, "unrelated staged file NOT swept into summary commit")
  end)

  -- 22. T5-R2-04: Retrying skipped task whose worktree slot was reused by another task allocates safe worktree on own branch with fresh base_sha
  test("delivery_gate: retrying skipped task whose worktree slot was reused allocates safe worktree on own branch with fresh base_sha", function()
    local tmp = H.tmpdir("wf-t5-r2-04")
    local fx = make_fixture(tmp, "r204", { auto_push_back_on_complete = true, max_rounds = 3 }, {
      { id = "T1", title = "Skipped T1", description = "d1", complexity = "simple", depends_on = {}, owns = { "a.lua" }, test_points = { "ok" }, accept_cmd = "true", status = "skipped", round = 2 },
      { id = "T2", title = "Done T2", description = "d2", complexity = "simple", depends_on = {}, owns = { "b.lua" }, test_points = { "ok" }, accept_cmd = "true", status = "done", round = 1 },
      { id = "T3", title = "Skipped T3", description = "d3", complexity = "simple", depends_on = {}, owns = { "c.lua" }, test_points = { "ok" }, accept_cmd = "true", status = "skipped", round = 2 },
    })

    local old_demand_sha = git.ref_sha(fx.clone_dir, "refs/heads/" .. fx.branch)
    -- Originally T1 ran in slot 1 (.worktrees/1), was skipped, then T2 reused slot 1 on branch-T2 and merged a commit into demand branch!
    local wt1_dir = fx.clone_dir .. ".worktrees/1"
    local wt_t1 = assert(git.ensure_worktree(fx.clone_dir, wt1_dir, fx.branch .. "-T1", fx.branch))
    -- Simulate T2 taking over slot 1 and committing onto demand branch
    local wt_t2 = assert(git.ensure_worktree(fx.clone_dir, wt1_dir, fx.branch .. "-T2", fx.branch))
    util.atomic_write(util.join_path(fx.clone_dir, "b.lua"), "return 'from-T2'\n")
    local new_demand_sha = assert(git.commit_files_in_clone(fx.clone_dir, { "b.lua" }, "T2: merged"))
    assert_true(new_demand_sha ~= old_demand_sha, "demand branch advanced after T2 merged")

    -- Both T1 and T3 still hold stale state references to slot 1 and old_demand_sha
    fx.st.tasks.T1.worktree_slot = 1
    fx.st.tasks.T1.worktree_dir = wt_t1.worktree_dir
    fx.st.tasks.T1.task_branch = fx.branch .. "-T1"
    fx.st.tasks.T1.base_sha = old_demand_sha

    fx.st.tasks.T2.worktree_slot = 1
    fx.st.tasks.T2.worktree_dir = wt_t2.worktree_dir
    fx.st.tasks.T2.task_branch = fx.branch .. "-T2"
    fx.st.tasks.T2.merged_sha = new_demand_sha

    fx.st.tasks.T3.worktree_slot = 1
    fx.st.tasks.T3.worktree_dir = wt1_dir
    fx.st.tasks.T3.task_branch = fx.branch .. "-T3"
    fx.st.tasks.T3.base_sha = old_demand_sha
    assert_true(state.save(fx.rdir, fx.st))

    -- Enter partial_delivery gate, then retry both skipped tasks T1 and T3
    local spawned = stub_daemon_panes()
    local ctx = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_kind, "partial_delivery", "halted at partial_delivery")

    local ok_ret, ret_res, ret_err = run_main_cmd(fx.iso_repo, { cmd = "resolve", run_dir = fx.rdir, action = "retry" })
    assert_true(ok_ret, "retry skipped tasks succeeded: " .. tostring(ret_err))
    assert_eq(#ret_res.retried_tasks, 2, "restored T1 and T3")

    local st_after_ret = assert(state.load(fx.rdir))
    assert_eq(st_after_ret.tasks.T1.worktree_dir, nil, "T1 stale reused worktree binding cleared")
    assert_eq(st_after_ret.tasks.T3.worktree_dir, nil, "T3 stale reused worktree binding cleared")

    -- Next daemon reconcile dispatches T1 and T3 into DISTINCT safe worktrees on their OWN branches with fresh base_sha!
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_human, false, "dispatched without error")
    assert_eq(ctx.st.tasks.T1.status, "working", "T1 dispatched")
    assert_eq(ctx.st.tasks.T3.status, "working", "T3 dispatched")
    assert_true(ctx.st.tasks.T1.worktree_dir ~= ctx.st.tasks.T3.worktree_dir, "T1 and T3 MUST NOT share a worktree directory")
    assert_true(ctx.st.tasks.T1.worktree_slot ~= ctx.st.tasks.T3.worktree_slot, "T1 and T3 allocated distinct slots")
    assert_true(git.worktree_branch_matches(ctx.st.tasks.T1.worktree_dir, fx.branch .. "-T1"), "T1 worktree strictly on T1 branch")
    assert_true(git.worktree_branch_matches(ctx.st.tasks.T3.worktree_dir, fx.branch .. "-T3"), "T3 worktree strictly on T3 branch")
    assert_eq(ctx.st.tasks.T1.base_sha, new_demand_sha, "T1 base_sha updated to latest demand branch")
    assert_eq(ctx.st.tasks.T3.base_sha, new_demand_sha, "T3 base_sha updated to latest demand branch")
    assert_true(ctx.st.tasks.T1.round <= 3 and ctx.st.tasks.T3.round <= 3, "retry rounds within max_rounds")
    assert_eq(#spawned, 2, "spawned workers for both T1 and T3")
  end)

  -- 23. T5-R2-05: Legacy summary state with waiting_human=true and waiting_kind=acceptance lacking baseline recovers on restart
  test("delivery_gate: legacy summary state with waiting_human=true and waiting_kind=acceptance lacking baseline recovers on restart", function()
    local tmp = H.tmpdir("wf-t5-r2-05")
    local fx = make_fixture(tmp, "r205", { auto_push_back_on_complete = false })
    util.atomic_write(util.join_path(fx.info.cache_root, fx.project, "project.toml"), 'test_cmd = "echo legacy-ok"\n')

    local sum_rel = util.join_path(fx.docs_dir, "03-summary.md")
    local sum_cache = util.join_path(fx.rdir, "03-summary.md")
    util.atomic_write(util.join_path(fx.clone_dir, sum_rel), "# Legacy Pre-T5 Summary\n")
    util.atomic_write(sum_cache, "# Legacy Pre-T5 Summary\n")
    assert(git.commit_files_in_clone(fx.clone_dir, { sum_rel }, "docs: legacy summary"))

    -- Real legacy state written when auto_push_back_on_complete=false: stage=summary, waiting_human=true, waiting_kind=acceptance, acceptance=nil
    fx.st.stage = "summary"
    fx.st.summary_path = sum_cache
    fx.st.acceptance = nil
    fx.st.pushed_back = nil
    state.set_waiting(fx.st, "acceptance", "All tasks completed; review 03-summary.md and approve push-back/merge", { "abort" }, nil)
    assert_true(state.save(fx.rdir, fx.st))

    -- Before daemon restart: manual push-back & menu refuse because baseline is missing
    assert_eq(#delivery.list_pushable_runs(fx.cfg), 0, "menu excludes legacy run without baseline")
    local ok_pb0 = run_main_cmd(fx.iso_repo, { cmd = "push-back", run_dir = fx.rdir, skip_prompt = true })
    assert_eq(ok_pb0, false, "manual push-back refuses legacy run before baseline recovery")

    -- Daemon restart clears stale acceptance wait, runs acceptance, and spawns summary
    local spawned = stub_daemon_panes()
    local ctx = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_human, false, "stale legacy acceptance wait cleared")
    assert_true(type(ctx.st.acceptance) == "table" and ctx.st.acceptance.status == "passed", "acceptance baseline established")
    assert_true(delivery.is_full_commit_sha(ctx.st.acceptance.branch_sha), "valid 40-char baseline SHA recorded")
    assert_eq(ctx.st.stage, "summary", "re-entered summary stage")
    assert_eq(#spawned, 1, "spawned fresh summary")

    -- After summary finishes, auto_push_back_on_complete=false parks cleanly back at waiting_kind=acceptance WITH valid baseline!
    finish_active_summary(ctx, "# Refreshed Summary\n")
    assert_eq(ctx.st.stage, "summary", "remains summary when auto_push=false")
    assert_eq(ctx.st.waiting_human, true, "parks at human confirmation")
    assert_eq(ctx.st.waiting_kind, "acceptance", "waiting_kind is acceptance")
    assert_eq(origin_has_branch(fx.origin, fx.branch), false, "did NOT auto-push when auto_push=false")

    -- Now menu includes it and manual wf push-back succeeds!
    assert_eq(#delivery.list_pushable_runs(fx.cfg), 1, "menu lists recovered run")
    local ok_pb1, res1, err1 = run_main_cmd(fx.iso_repo, { cmd = "push-back", run_dir = fx.rdir, skip_prompt = true })
    assert_true(ok_pb1, "manual push-back succeeds after recovery: " .. tostring(err1))
    assert_eq(res1.ok, true, "push-back ok")
    assert_true(origin_has_branch(fx.origin, fx.branch), "pushed to origin")
    H.restore_stubs()

    -- Verify another real gate lacking baseline (e.g., acceptance_failed with branch_error) is NOT cleared by legacy recovery
    local tmp2 = H.tmpdir("wf-t5-r2-05-preserve")
    local fx2 = make_fixture(tmp2, "r205pres", { auto_push_back_on_complete = false })
    fx2.st.stage = "summary"
    fx2.st.acceptance = { status = "branch_error", ok = false, branch_sha = nil, error = "wrong branch" }
    state.set_waiting(fx2.st, "acceptance_failed", "branch mismatch", { "retry", "abort" }, nil)
    assert_true(state.save(fx2.rdir, fx2.st))
    local ctx_p = { cfg = fx2.cfg, st = assert(state.load(fx2.rdir)), rdir = fx2.rdir }
    stub_daemon_panes()
    daemon.reconcile_once(ctx_p)
    assert_eq(ctx_p.st.waiting_human, true, "real acceptance_failed gate preserved")
    assert_eq(ctx_p.st.waiting_kind, "acceptance_failed", "waiting_kind preserved")
  end)

  -- 24. T5-R2-06: Incomplete acceptance record (missing ok / contradictory status) and symbolic branch_sha="HEAD" are rejected
  test("delivery_gate: incomplete acceptance record without ok field and symbolic branch_sha=HEAD are rejected", function()
    local tmp = H.tmpdir("wf-t5-r2-06")
    local fx = make_fixture(tmp, "r206", { auto_push_back_on_complete = false })

    local real_sha = git.ref_sha(fx.clone_dir, "refs/heads/" .. fx.branch)
    local sum_rel = util.join_path(fx.docs_dir, "03-summary.md")
    local sum_cache = util.join_path(fx.rdir, "03-summary.md")
    util.atomic_write(util.join_path(fx.clone_dir, sum_rel), "# Summary\n")
    util.atomic_write(sum_cache, "# Summary\n")
    assert(git.commit_files_in_clone(fx.clone_dir, { sum_rel }, "docs: add summary"))

    fx.st.summary_path = sum_cache
    fx.st.stage = "summary"

    -- Case A: status=failed, exit_code=1, but ok field is MISSING (nil)
    fx.st.acceptance = {
      status = "failed",
      exit_code = 1,
      cmd = "pytest",
      branch_sha = real_sha,
      at = util.now_iso(),
    }
    assert_true(state.save(fx.rdir, fx.st))
    local ok_a, reasons_a, detail_a = delivery.check(fx.cfg, fx.rdir, fx.st)
    assert_eq(ok_a, false, "missing ok field on failed acceptance rejected")
    assert_true(detail_a.codes.acceptance_failed == true, "sets acceptance_failed code")
    local ok_pb_a = run_main_cmd(fx.iso_repo, { cmd = "push-back", run_dir = fx.rdir, skip_prompt = true })
    assert_eq(ok_pb_a, false, "wf push-back rejects missing ok field")

    -- Case B: contradictory ok=true with status=passed and exit_code=2
    fx.st.acceptance = {
      status = "passed",
      ok = true,
      exit_code = 2,
      cmd = "pytest",
      branch_sha = real_sha,
      at = util.now_iso(),
    }
    assert_true(state.save(fx.rdir, fx.st))
    local ok_b, _, detail_b = delivery.check(fx.cfg, fx.rdir, fx.st)
    assert_eq(ok_b, false, "contradictory ok=true with non-zero exit_code rejected")
    assert_true(detail_b.codes.acceptance_failed == true, "sets acceptance_failed code")

    -- Case C: movable symbolic ref branch_sha = "HEAD" (even with ok=true, status=passed, exit_code=0)
    -- Plus a new non-docs commit so HEAD would have matched itself if not validated!
    util.atomic_write(util.join_path(fx.clone_dir, "src/sneaky_head.lua"), "return 1\n")
    assert(git.commit_files_in_clone(fx.clone_dir, { "src/sneaky_head.lua" }, "feat: move HEAD"))
    fx.st.acceptance = {
      status = "passed",
      ok = true,
      configured = true,
      cmd = "echo ok",
      exit_code = 0,
      timed_out = false,
      branch_sha = "HEAD",
      at = util.now_iso(),
    }
    assert_true(state.save(fx.rdir, fx.st))
    local base_ok, base_err = delivery.validate_acceptance_baseline_sha(fx.st)
    assert_eq(base_ok, false, "HEAD rejected as movable baseline ref")
    assert_true(tostring(base_err):find("HEAD", 1, true) ~= nil, "error names HEAD")
    local ok_c, _, detail_c = delivery.check(fx.cfg, fx.rdir, fx.st)
    assert_eq(ok_c, false, "delivery.check rejects branch_sha=HEAD")
    assert_true(detail_c.codes.acceptance_missing == true, "sets acceptance_missing for HEAD")
    assert_true(detail_c.codes.post_acceptance_changes == true, "post_acceptance_changes also rejects HEAD")
    local ok_pb_c = run_main_cmd(fx.iso_repo, { cmd = "push-back", run_dir = fx.rdir, skip_prompt = true })
    assert_eq(ok_pb_c, false, "wf push-back rejects branch_sha=HEAD")
    assert_eq(origin_has_branch(fx.origin, fx.branch), false, "origin untouched")
  end)

  -- 25. T5-R2-07: Audit section appends full acceptance record even when summary body mentions gate name without acceptance details
  test("delivery_gate: summary audit appends full acceptance record even when model body mentions gate name without acceptance details", function()
    local tmp = H.tmpdir("wf-t5-r2-07")
    local fx = make_fixture(tmp, "r207", { auto_push_back_on_complete = true }, {
      { id = "T1", title = "Done", description = "d1", complexity = "simple", depends_on = {}, owns = { "a.lua" }, test_points = { "ok" }, accept_cmd = "true", status = "done", round = 1 },
      { id = "T2", title = "Skipped", description = "d2", complexity = "simple", depends_on = {}, owns = { "b.lua" }, test_points = { "ok" }, accept_cmd = "true", status = "skipped", round = 1 },
    })
    util.atomic_write(util.join_path(fx.info.cache_root, fx.project, "project.toml"), 'test_cmd = "exit 7"\n')

    local spawned = stub_daemon_panes()
    local ctx = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
    -- 1. Hit partial_delivery -> accept
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_kind, "partial_delivery", "hit partial_delivery")
    assert_true(run_main_cmd(fx.iso_repo, { cmd = "resolve", run_dir = fx.rdir, action = "accept", reason = "ship T1 only" }), "accept partial_delivery")

    -- 2. Hit acceptance_failed -> accept
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_kind, "acceptance_failed", "hit acceptance_failed")
    local acc_sha = ctx.st.acceptance.branch_sha
    assert_true(run_main_cmd(fx.iso_repo, { cmd = "resolve", run_dir = fx.rdir, action = "accept", reason = "known flake" }), "accept acceptance_failed")

    -- 3. Spawns summary -> model mentions ONLY the gate names WITHOUT acceptance facts/timestamps/branch_sha!
    daemon.reconcile_once(ctx)
    assert_eq(#spawned, 1, "spawned summary")
    local misleading_body = "# 验收汇总\n\n本次运行出现 partial_delivery 与 acceptance_failed（测试失败）。\n"
    finish_active_summary(ctx, misleading_body)
    assert_eq(ctx.st.stage, "done", "completed & pushed")

    local da = ctx.st.delivery_acceptances
    local expected_partial_rec = string.format("partial_delivery accepted at %s (skipped: T2)", tostring(da.partial_delivery.at))
    local expected_acc_rec = string.format(
      "acceptance_failed accepted at %s (status=failed, exit=7, branch_sha=%s)",
      tostring(da.acceptance_failed.at),
      tostring(acc_sha):sub(1, 12)
    )

    -- Verify BOTH cached summary AND pushed origin branch 03-summary.md contain full acceptance records!
    local cached_sum = assert(util.read_file(util.join_path(fx.rdir, "03-summary.md")))
    local branch_sum = assert(git.show_file_at_ref(fx.origin, fx.branch, util.join_path(fx.docs_dir, "03-summary.md")))
    for label, txt in pairs({ cache = cached_sum, origin_branch = branch_sum }) do
      assert_true(txt:find(expected_partial_rec, 1, true) ~= nil, label .. " contains full partial_delivery acceptance record")
      assert_true(txt:find(expected_acc_rec, 1, true) ~= nil, label .. " contains full acceptance_failed acceptance record with time & branch_sha")
    end

    -- Idempotency: re-running ensure_summary_audit_sections does not duplicate records
    local once_more = delivery.ensure_summary_audit_sections(ctx.st, cached_sum)
    local _, count_acc = once_more:gsub("acceptance_failed accepted at ", "")
    assert_eq(count_acc, 1, "ensure_summary_audit_sections is idempotent without duplicating records")
  end)

  -- 26. T5-R2-08: Literal backslash filename resembling docs_dir is rejected as outside docs_dir
  test("delivery_gate: literal backslash filename resembling docs_dir is treated as outside docs_dir and rejected", function()
    local tmp = H.tmpdir("wf-t5-r2-08")
    local fx = make_fixture(tmp, "r208", { auto_push_back_on_complete = true })

    local acc_sha = git.ref_sha(fx.clone_dir, "refs/heads/" .. fx.branch)
    local sum_rel = util.join_path(fx.docs_dir, "03-summary.md")
    local sum_cache = util.join_path(fx.rdir, "03-summary.md")
    util.atomic_write(util.join_path(fx.clone_dir, sum_rel), "# Summary\n")
    util.atomic_write(sum_cache, "# Summary\n")
    assert(git.commit_files_in_clone(fx.clone_dir, { sum_rel }, "docs: add summary"))

    -- Create a file at repo root whose literal POSIX filename contains backslashes: "docs\work-r208\code.lua"
    local bslash_name = fx.docs_dir:gsub("/", "\\") .. "\\code.lua"
    assert_eq(delivery.is_path_in_docs_dir(bslash_name, fx.docs_dir), false, "is_path_in_docs_dir rejects literal backslash filename")
    assert_eq(delivery.is_path_in_docs_dir(fx.docs_dir .. "/03-summary.md", fx.docs_dir), true, "real forward-slash docs_dir path still allowed")

    util.atomic_write(util.join_path(fx.clone_dir, bslash_name), "return 'not-in-docs'\n")
    assert(git.commit_files_in_clone(fx.clone_dir, { bslash_name }, "feat: literal backslash file"))

    fx.st.acceptance = { status = "passed", ok = true, configured = true, cmd = "echo ok", exit_code = 0, branch_sha = acc_sha, at = util.now_iso() }
    fx.st.summary_path = sum_cache
    fx.st.stage = "summary"
    assert_true(state.save(fx.rdir, fx.st))

    -- Direct delivery.check, manual wf push-back, and automatic daemon delivery MUST all reject!
    local ok_del, _, detail = delivery.check(fx.cfg, fx.rdir, fx.st)
    assert_eq(ok_del, false, "delivery.check rejects literal backslash filename")
    assert_true(detail.codes.post_acceptance_changes == true, "flagged as post_acceptance_changes")
    assert_true(util.contains(detail.post_acceptance_outside, bslash_name), "outside list preserves exact literal backslash filename")

    local ok_pb, _, pb_err = run_main_cmd(fx.iso_repo, { cmd = "push-back", run_dir = fx.rdir, skip_prompt = true })
    assert_eq(ok_pb, false, "manual push-back rejects literal backslash filename")
    assert_true(pb_err:find(bslash_name, 1, true) ~= nil, "push-back error names literal backslash file")
    assert_eq(origin_has_branch(fx.origin, fx.branch), false, "origin untouched by manual push-back")

    stub_daemon_panes()
    local ctx = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_human, true, "daemon halts on literal backslash non-docs file")
    assert_eq(ctx.st.waiting_kind, "delivery_blocked", "daemon sets delivery_blocked")
    assert_eq(origin_has_branch(fx.origin, fx.branch), false, "origin untouched by daemon")
  end)

  -- 27. T5-R2-10: branch_error acceptance gate hides accept in Rex menus and Discuss brief while keeping accept for test failures
  test("delivery_gate: branch_error acceptance gate hides accept in Rex menus and Discuss brief while keeping accept for test failures", function()
    local tmp = H.tmpdir("wf-t5-r2-10")
    local fx = make_fixture(tmp, "r210", { auto_push_back_on_complete = false, notify_conductor_on_gate = true })

    -- Stub rex.action & rex.ui.pick and load real rex/init.lua to inspect actual menu items!
    local registered_actions = {}
    local picked_items = nil
    H.stub(rex, "action", function(def)
      registered_actions[def.name] = def.run
    end)
    H.stub(rex, "ui", {
      pick = function(opts)
        picked_items = opts.items or {}
        return nil
      end,
      input = function() return nil end,
    })
    H.stub(config, "load_models", function() return fx.cfg end)
    local init_chunk, init_err = loadfile(util.join_path(H.REPO_ROOT, "rex", "init.lua"))
    assert_true(init_chunk ~= nil, "rex/init.lua loaded: " .. tostring(init_err))
    local ok_init, err_init = pcall(init_chunk)
    assert_true(ok_init, "rex/init.lua executed: " .. tostring(err_init))
    assert_true(type(registered_actions.wf_resolve_gate) == "function", "wf_resolve_gate registered")
    assert_true(type(registered_actions.wf_gate_alert) == "function", "wf_gate_alert registered")

    local function has_item_id(items, id)
      for _, it in ipairs(items or {}) do
        if it.id == id then return true end
      end
      return false
    end

    -- Case A: acceptance_failed with status = "branch_error"
    fx.st.acceptance = {
      status = "branch_error",
      ok = false,
      branch_sha = nil,
      error = "clone checked out other-branch",
      at = util.now_iso(),
    }
    state.set_waiting(fx.st, "acceptance_failed", "验收前工作树分支校验失败: wrong branch", { "retry", "abort" }, nil)
    assert_true(state.save(fx.rdir, fx.st))

    assert_eq(delivery.is_branch_error_acceptance(fx.st), true, "is_branch_error_acceptance true")
    assert_eq(delivery.gate_allows_action(fx.st, "accept"), false, "gate_allows_action(accept) false for branch_error")
    assert_eq(delivery.gate_allows_action(fx.st, "retry"), true, "gate_allows_action(retry) true for branch_error")

    -- Check wf_resolve_gate menu items
    picked_items = nil
    registered_actions.wf_resolve_gate({}, { run_dir = fx.rdir })
    assert_true(picked_items ~= nil, "wf_resolve_gate showed picker")
    assert_eq(has_item_id(picked_items, "accept"), false, "wf_resolve_gate hides accept for branch_error")
    assert_eq(has_item_id(picked_items, "retry"), true, "wf_resolve_gate offers retry for branch_error")
    assert_eq(has_item_id(picked_items, "abort"), true, "wf_resolve_gate offers abort for branch_error")

    -- Check wf_gate_alert menu items
    picked_items = nil
    registered_actions.wf_gate_alert({}, { run_dir = fx.rdir })
    assert_true(picked_items ~= nil, "wf_gate_alert showed picker")
    assert_eq(has_item_id(picked_items, "accept"), false, "wf_gate_alert hides accept for branch_error")
    assert_eq(has_item_id(picked_items, "retry"), true, "wf_gate_alert offers retry for branch_error")

    -- Check Discuss latest-gate.md brief generated by handoff.notify_conductor_if_needed
    H.stub(rexc, "block_exists", function() return true end)
    H.stub(rexc, "send_text_to_block", function() return { ok = true } end)
    H.stub(rexc, "capture_block", function() return "latest-gate.md" end)
    handoff.notify_conductor_if_needed(fx.cfg, fx.rdir, fx.st)
    local brief_branch_err = assert(util.read_file(util.join_path(handoff.handoff_dir(fx.rdir), "latest-gate.md")))
    assert_eq(brief_branch_err:find("action=accept", 1, true), nil, "Discuss brief omits action=accept for branch_error")
    assert_true(brief_branch_err:find("action=retry", 1, true) ~= nil, "Discuss brief guides action=retry for branch_error")

    -- Case B: normal acceptance_failed (status = "failed") MUST still offer accept in both menus and Discuss brief
    fx.st.acceptance = {
      status = "failed",
      ok = false,
      exit_code = 1,
      cmd = "pytest",
      branch_sha = git.ref_sha(fx.clone_dir, "refs/heads/" .. fx.branch),
      at = util.now_iso(),
    }
    fx.st.last_conductor_notify_key = nil
    fx.st.conductor_notify_state = nil
    state.set_waiting(fx.st, "acceptance_failed", "全量验收测试失败 (exit=1)", { "retry", "accept", "abort" }, nil)
    assert_true(state.save(fx.rdir, fx.st))

    assert_eq(delivery.gate_allows_action(fx.st, "accept"), true, "gate_allows_action(accept) true for test failure")

    picked_items = nil
    registered_actions.wf_resolve_gate({}, { run_dir = fx.rdir })
    assert_eq(has_item_id(picked_items, "accept"), true, "wf_resolve_gate offers accept for test failure")

    picked_items = nil
    registered_actions.wf_gate_alert({}, { run_dir = fx.rdir })
    assert_eq(has_item_id(picked_items, "accept"), true, "wf_gate_alert offers accept for test failure")

    handoff.notify_conductor_if_needed(fx.cfg, fx.rdir, fx.st)
    local brief_test_fail = assert(util.read_file(util.join_path(handoff.handoff_dir(fx.rdir), "latest-gate.md")))
    assert_true(brief_test_fail:find("action=accept", 1, true) ~= nil, "Discuss brief includes action=accept for test failure")
  end)

  -- 28. T5-R3-01: pending_push_sha recovery honors abort, freeze, and newly added tasks without falsely marking done or re-pushing
  test("delivery_gate: pending_push_sha recovery honors abort, freeze, and newly added tasks without falsely marking done or re-pushing", function()
    local function make_landed_post_save_crash(tmp_name, tag)
      local tmp = H.tmpdir(tmp_name)
      local fx = make_fixture(tmp, tag, { auto_push_back_on_complete = true })
      util.atomic_write(util.join_path(fx.info.cache_root, fx.project, "project.toml"), 'test_cmd = "echo ok"\n')
      stub_daemon_panes()

      local push_calls = 0
      local orig_push = git.push_back_to_origin
      H.stub(git, "push_back_to_origin", function(...)
        push_calls = push_calls + 1
        return orig_push(...)
      end)

      local orig_save = state.save
      local fail_done_save = true
      H.stub(state, "save", function(rdir, st_arg, opts)
        if fail_done_save and type(st_arg) == "table" and st_arg.stage == "done" and st_arg.pushed_back == true then
          return nil, "simulated post-push save failure"
        end
        return orig_save(rdir, st_arg, opts)
      end)

      local ctx = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
      daemon.reconcile_once(ctx)
      finish_active_summary(ctx, "# Landed Summary\n")
      assert_eq(push_calls, 1, tag .. ": initial push executed once")
      local disk_mid = assert(state.load(fx.rdir))
      local landed_sha = disk_mid.pending_push_sha
      assert_true(delivery.is_full_commit_sha(landed_sha), tag .. ": pending_push_sha persisted")
      assert_eq(git.ref_sha(fx.origin, "refs/heads/" .. fx.branch), landed_sha, tag .. ": origin received commit")

      fail_done_save = false
      H.stub(state, "save", orig_save)
      return fx, landed_sha, function() return push_calls end
    end

    -- 28a: After post-push save failure, run is aborted (even with stale pending_push_sha left on disk)
    local fx_a, sha_a, pushes_a = make_landed_post_save_crash("wf-t5-r3-01-abort", "r301ab")
    local st_a = assert(state.load(fx_a.rdir))
    st_a.stage = "aborted"
    st_a.pending_push_sha = sha_a -- explicitly keep stale pending_push_sha to test defense-in-depth
    assert_true(state.save(fx_a.rdir, st_a, { is_control = true }))

    local raw_before_a = assert(util.read_file(state.state_path(fx_a.rdir)))
    local ok_pb_a, _, err_pb_a = run_main_in_process(fx_a.iso_repo, { cmd = "push-back", run_dir = fx_a.rdir, skip_prompt = true })
    assert_eq(ok_pb_a, false, "manual push-back MUST refuse aborted run even if pending_push_sha landed")
    assert_true(err_pb_a:find("aborted", 1, true) ~= nil, "error cites aborted")
    local raw_after_a = assert(util.read_file(state.state_path(fx_a.rdir)))
    assert_eq(raw_after_a, raw_before_a, "F018: refused push-back on aborted run leaves state.json byte-for-byte unchanged")
    local disk_a = assert(state.load(fx_a.rdir))
    assert_eq(disk_a.stage, "aborted", "aborted stage preserved after manual push-back")
    assert_eq(disk_a.pushed_back, nil, "not marked pushed_back")
    assert_eq(pushes_a(), 1, "no extra git push on aborted run")

    local ctx_a = { cfg = fx_a.cfg, st = assert(state.load(fx_a.rdir)), rdir = fx_a.rdir }
    daemon.reconcile_once(ctx_a)
    assert_eq(ctx_a.st.stage, "aborted", "daemon keeps aborted stage")
    assert_eq(pushes_a(), 1, "daemon does not re-push aborted run")
    H.restore_stubs()

    -- 28b: After post-push save failure, run is frozen (even with stale pending_push_sha left on disk)
    local fx_f, sha_f, pushes_f = make_landed_post_save_crash("wf-t5-r3-01-freeze", "r301fr")
    local st_f = assert(state.load(fx_f.rdir))
    st_f.freeze_dispatch = true
    st_f.freeze_reason = "CR-001 freeze after crash"
    state.set_waiting(st_f, "spec_change", "CR-001 freeze after crash", { "unfreeze", "abort" }, nil)
    st_f.pending_push_sha = sha_f
    assert_true(state.save(fx_f.rdir, st_f, { is_control = true }))

    -- Manual push-back on frozen run carrying landed pending_push_sha MUST refuse with ZERO state.json mutation (F018)!
    local raw_before_f = assert(util.read_file(state.state_path(fx_f.rdir)))
    local ok_pb_f0, _, err_pb_f0 = run_main_in_process(fx_f.iso_repo, { cmd = "push-back", run_dir = fx_f.rdir, skip_prompt = true })
    assert_eq(ok_pb_f0, false, "manual push-back refuses frozen run even with landed pending_push_sha")
    assert_true(err_pb_f0:find("冻结", 1, true) ~= nil, "manual push-back explains freeze")
    assert_eq(assert(util.read_file(state.state_path(fx_f.rdir))), raw_before_f, "F018: refused push-back on frozen run leaves state.json byte-for-byte unchanged")

    -- Daemon reconcile cleans stale pending_push_sha, records landed_push_sha, preserves freeze_dispatch, does not mark done
    local ctx_f = { cfg = fx_f.cfg, st = assert(state.load(fx_f.rdir)), rdir = fx_f.rdir }
    daemon.reconcile_once(ctx_f)
    assert_true(ctx_f.st.stage ~= "done", "daemon MUST NOT mark frozen run done on pending_push_sha recovery")
    assert_eq(ctx_f.st.freeze_dispatch, true, "daemon preserves freeze_dispatch")
    assert_eq(ctx_f.st.pending_push_sha, nil, "daemon cleared stale pending_push_sha")
    assert_eq(ctx_f.st.landed_push_sha, sha_f, "daemon recorded landed_push_sha")
    assert_eq(pushes_f(), 1, "no extra git push while frozen")

    local raw_before_f2 = assert(util.read_file(state.state_path(fx_f.rdir)))
    local ok_pb_f, _, err_pb_f = run_main_in_process(fx_f.iso_repo, { cmd = "push-back", run_dir = fx_f.rdir, skip_prompt = true })
    assert_eq(ok_pb_f, false, "manual push-back refuses frozen run")
    assert_true(err_pb_f:find("冻结", 1, true) ~= nil, "manual push-back explains freeze")
    assert_eq(assert(util.read_file(state.state_path(fx_f.rdir))), raw_before_f2, "F018: second refused push-back leaves state.json unchanged")

    -- Once unfrozen without new tasks, daemon completes done via landed_push_sha with ZERO duplicate push!
    assert_true(run_main_in_process(fx_f.iso_repo, { cmd = "resolve", run_dir = fx_f.rdir, action = "unfreeze" }))
    local ctx_f2 = { cfg = fx_f.cfg, st = assert(state.load(fx_f.rdir)), rdir = fx_f.rdir }
    daemon.reconcile_once(ctx_f2)
    assert_eq(ctx_f2.st.stage, "done", "unfrozen run completes cleanly")
    assert_eq(ctx_f2.st.pushed_back, true, "pushed_back=true after unfreeze")
    assert_eq(ctx_f2.st.pushed_sha, sha_f, "pushed_sha matches landed_sha")
    assert_eq(pushes_f(), 1, "ZERO duplicate git push after unfreeze!")
    H.restore_stubs()

    -- 28c: After post-push save failure, load-plan adds new unfinished task T2 -> must NOT mark done!
    local fx_p, sha_p, pushes_p = make_landed_post_save_crash("wf-t5-r3-01-plan", "r301pl")
    local plan_path = util.join_path(fx_p.rdir, "02-plan.json")
    assert_true(util.write_json(plan_path, {
      work = fx_p.work,
      tasks = {
        { id = "T1", title = "Task 1", description = "d1", complexity = "simple", depends_on = {}, owns = { "src/t1.lua" }, test_points = { "ok" }, accept_cmd = "true" },
        { id = "T2", title = "Follow-up Task 2", description = "d2", complexity = "simple", depends_on = { "T1" }, owns = { "src/t2.lua" }, test_points = { "ok" }, accept_cmd = "true" },
      },
    }))
    local ok_lp, _, err_lp = run_main_in_process(fx_p.iso_repo, { cmd = "load-plan", run_dir = fx_p.rdir, plan_path = plan_path })
    assert_true(ok_lp, "load-plan succeeded: " .. tostring(err_lp))
    local disk_p = assert(state.load(fx_p.rdir))
    assert_eq(disk_p.stage, "working", "load-plan moved stage back to working")
    assert_eq(disk_p.pending_push_sha, nil, "load-plan cleared pending_push_sha")
    assert_eq(disk_p.landed_push_sha, sha_p, "load-plan recorded landed_push_sha")
    assert_eq(disk_p.tasks.T2.status, "pending", "T2 added as pending")

    -- Even if stale pending_push_sha were still present alongside unfinished T2, manual push-back refuses
    -- WITHOUT modifying state.json (byte-for-byte identical), and daemon reconciles without marking done!
    disk_p.pending_push_sha = sha_p
    assert_true(state.save(fx_p.rdir, disk_p, { is_control = true }))
    local raw_before_p = assert(util.read_file(state.state_path(fx_p.rdir)))
    local ok_pb_p, _, err_pb_p = run_main_in_process(fx_p.iso_repo, { cmd = "push-back", run_dir = fx_p.rdir, skip_prompt = true })
    assert_eq(ok_pb_p, false, "manual push-back refuses run with newly added unfinished task")
    assert_true(err_pb_p:find("T2", 1, true) ~= nil, "error names unfinished task T2")
    assert_eq(assert(util.read_file(state.state_path(fx_p.rdir))), raw_before_p, "F018: refused push-back with unfinished T2 leaves state.json byte-for-byte unchanged")

    local ctx_p = { cfg = fx_p.cfg, st = assert(state.load(fx_p.rdir)), rdir = fx_p.rdir }
    daemon.reconcile_once(ctx_p)
    assert_true(ctx_p.st.stage ~= "done", "daemon MUST NOT mark run done when T2 is unfinished")
    assert_eq(ctx_p.st.pending_push_sha, nil, "daemon cleared stale pending_push_sha")
    assert_eq(ctx_p.st.landed_push_sha, sha_p, "daemon preserved landed_push_sha")
    assert_eq(pushes_p(), 1, "no extra git push while T2 unfinished")
  end)

  -- 29. T5-R3-02: Post-pre-push-save concurrent freeze, abort, override, and second push-back respect mutual exclusion and preserve control state
  test("delivery_gate: post-pre-push-save concurrent freeze, abort, override, and second push-back respect mutual exclusion and preserve control state", function()
    -- 29a: Auto path - freeze injected AFTER pre-push save succeeds, BEFORE git push executes
    local tmp1 = H.tmpdir("wf-t5-r3-02-auto-postpre")
    local fx1 = make_fixture(tmp1, "r302af", { auto_push_back_on_complete = true })
    util.atomic_write(util.join_path(fx1.info.cache_root, fx1.project, "project.toml"), 'test_cmd = "echo ok"\n')
    stub_daemon_panes()
    local push_calls1 = 0
    local orig_push1 = git.push_back_to_origin
    H.stub(git, "push_back_to_origin", function(...)
      push_calls1 = push_calls1 + 1
      return orig_push1(...)
    end)
    local ctx1 = { cfg = fx1.cfg, st = assert(state.load(fx1.rdir)), rdir = fx1.rdir }
    daemon.reconcile_once(ctx1)

    local orig_save1 = state.save
    local injected1 = false
    H.stub(state, "save", function(rdir, st_arg, opts)
      local is_pre = (not injected1 and type(st_arg) == "table" and st_arg.pending_push_sha ~= nil)
      local ok, err, extra = orig_save1(rdir, st_arg, opts)
      if is_pre and ok then
        injected1 = true
        -- Inject concurrent CR freeze AFTER pre-push save succeeded and released .state.wlock!
        local ok_cr, _, err_cr = run_main_in_process(fx1.iso_repo, { cmd = "cr", run_dir = rdir, reason = "post-pre-save freeze" })
        assert_true(ok_cr, "concurrent CR succeeded: " .. tostring(err_cr))
      end
      return ok, err, extra
    end)

    finish_active_summary(ctx1, "# Auto Post-Pre Freeze\n")
    assert_true(injected1, "freeze injected after pre-push save succeeded")
    assert_eq(push_calls1, 0, "auto git push cancelled after post-pre-save freeze")
    assert_eq(origin_has_branch(fx1.origin, fx1.branch), false, "origin untouched")
    local disk1 = assert(state.load(fx1.rdir))
    assert_eq(disk1.freeze_dispatch, true, "freeze_dispatch preserved on disk")
    assert_eq(disk1.pending_push_sha, nil, "pending_push_sha cleared")
    assert_true(disk1.stage ~= "done", "stage not done")
    H.restore_stubs()

    -- 29b: Manual path - abort injected AFTER pre-push save succeeds, BEFORE git push executes
    local tmp2 = H.tmpdir("wf-t5-r3-02-man-postpre")
    local fx2 = make_fixture(tmp2, "r302ma", { auto_push_back_on_complete = false })
    local acc2 = git.ref_sha(fx2.clone_dir, "refs/heads/" .. fx2.branch)
    local sum_rel2 = util.join_path(fx2.docs_dir, "03-summary.md")
    local sum_cache2 = util.join_path(fx2.rdir, "03-summary.md")
    util.atomic_write(util.join_path(fx2.clone_dir, sum_rel2), "# Manual Post-Pre Abort\n\n未配置全量测试。\n")
    util.atomic_write(sum_cache2, "# Manual Post-Pre Abort\n\n未配置全量测试。\n")
    assert(git.commit_files_in_clone(fx2.clone_dir, { sum_rel2 }, "docs: add summary"))
    fx2.st.acceptance = { status = "not_configured", ok = true, configured = false, branch_sha = acc2, at = util.now_iso() }
    fx2.st.summary_path = sum_cache2
    fx2.st.stage = "summary"
    assert_true(state.save(fx2.rdir, fx2.st))

    local push_calls2 = 0
    local orig_push2 = git.push_back_to_origin
    H.stub(git, "push_back_to_origin", function(...)
      push_calls2 = push_calls2 + 1
      return orig_push2(...)
    end)
    local orig_save2 = state.save
    local injected2 = false
    H.stub(state, "save", function(rdir, st_arg, opts)
      local is_pre = (not injected2 and type(st_arg) == "table" and st_arg.pending_push_sha ~= nil)
      local ok, err, extra = orig_save2(rdir, st_arg, opts)
      if is_pre and ok then
        injected2 = true
        assert_true(run_main_in_process(fx2.iso_repo, { cmd = "resolve", run_dir = rdir, action = "abort" }))
      end
      return ok, err, extra
    end)

    local ok_m2, _, err_m2 = run_main_in_process(fx2.iso_repo, { cmd = "push-back", run_dir = fx2.rdir, skip_prompt = true })
    assert_true(injected2, "abort injected after manual pre-push save")
    assert_eq(ok_m2, false, "manual push-back refused after post-pre-save abort")
    assert_eq(push_calls2, 0, "manual git push cancelled before execution")
    assert_eq(origin_has_branch(fx2.origin, fx2.branch), false, "origin untouched")
    local disk2 = assert(state.load(fx2.rdir))
    assert_eq(disk2.stage, "aborted", "aborted preserved on disk")
    assert_eq(disk2.pending_push_sha, nil, "pending_push_sha cleared")
    H.restore_stubs()

    -- 29c: Concurrent second push-back (manual + daemon) while first push-back is in flight
    local tmp3 = H.tmpdir("wf-t5-r3-02-concurrent-push")
    local fx3 = make_fixture(tmp3, "r302dup", { auto_push_back_on_complete = true })
    local acc3 = git.ref_sha(fx3.clone_dir, "refs/heads/" .. fx3.branch)
    local sum_rel3 = util.join_path(fx3.docs_dir, "03-summary.md")
    local sum_cache3 = util.join_path(fx3.rdir, "03-summary.md")
    util.atomic_write(util.join_path(fx3.clone_dir, sum_rel3), "# Concurrent Push Summary\n\n未配置全量测试。\n")
    util.atomic_write(sum_cache3, "# Concurrent Push Summary\n\n未配置全量测试。\n")
    assert(git.commit_files_in_clone(fx3.clone_dir, { sum_rel3 }, "docs: add summary"))
    fx3.st.acceptance = { status = "not_configured", ok = true, configured = false, branch_sha = acc3, at = util.now_iso() }
    fx3.st.summary_path = sum_cache3
    fx3.st.stage = "summary"
    assert_true(state.save(fx3.rdir, fx3.st))

    stub_daemon_panes()
    local push_calls3 = 0
    local second_man_ok, second_man_err = nil, nil
    local orig_push3 = git.push_back_to_origin
    H.stub(git, "push_back_to_origin", function(...)
      push_calls3 = push_calls3 + 1
      if push_calls3 == 1 then
        -- While push 1 is in flight (pending_push_sha on disk, origin NOT updated yet):
        -- 1) Second manual wf push-back MUST be rejected!
        second_man_ok, _, second_man_err = run_main_in_process(fx3.iso_repo, { cmd = "push-back", run_dir = fx3.rdir, skip_prompt = true })
        -- 2) Concurrent daemon reconcile_once MUST defer without pushing or clobbering pending_push_sha!
        local ctx_conc = { cfg = fx3.cfg, st = assert(state.load(fx3.rdir)), rdir = fx3.rdir }
        daemon.reconcile_once(ctx_conc)
      end
      return orig_push3(...)
    end)

    local ok_p1, res_p1, err_p1 = run_main_in_process(fx3.iso_repo, { cmd = "push-back", run_dir = fx3.rdir, skip_prompt = true })
    assert_true(ok_p1, "first push-back succeeded: " .. tostring(err_p1))
    assert_eq(res_p1.ok, true, "first push-back ok")
    assert_eq(second_man_ok, false, "concurrent second manual push-back MUST be rejected")
    assert_true(second_man_err:find("进行中的推回", 1, true) ~= nil or second_man_err:find("in progress", 1, true) ~= nil, "second push-back error explains in-flight push")
    assert_eq(push_calls3, 1, "git push executed strictly ONCE across concurrent callers")
    local disk3 = assert(state.load(fx3.rdir))
    assert_eq(disk3.stage, "done", "first push-back finalized done")
    assert_eq(disk3.pushed_back, true, "pushed_back=true")
    assert_eq(disk3.pending_push_sha, nil, "pending_push_sha cleared")
    H.restore_stubs()

    -- 29d: Concurrent abort & non-blocking override DURING git push (after push lands on origin, before final save)
    -- Part D1: Manual push + concurrent abort during git push -> preserves aborted, records landed_push_sha, does NOT mark done
    local tmp4 = H.tmpdir("wf-t5-r3-02-during-abort")
    local fx4 = make_fixture(tmp4, "r302da", { auto_push_back_on_complete = false })
    local acc4 = git.ref_sha(fx4.clone_dir, "refs/heads/" .. fx4.branch)
    local sum_rel4 = util.join_path(fx4.docs_dir, "03-summary.md")
    local sum_cache4 = util.join_path(fx4.rdir, "03-summary.md")
    util.atomic_write(util.join_path(fx4.clone_dir, sum_rel4), "# During Push Abort\n\n未配置全量测试。\n")
    util.atomic_write(sum_cache4, "# During Push Abort\n\n未配置全量测试。\n")
    local sum_sha4 = assert(git.commit_files_in_clone(fx4.clone_dir, { sum_rel4 }, "docs: add summary"))
    fx4.st.acceptance = { status = "not_configured", ok = true, configured = false, branch_sha = acc4, at = util.now_iso() }
    fx4.st.summary_path = sum_cache4
    fx4.st.stage = "summary"
    assert_true(state.save(fx4.rdir, fx4.st))

    local orig_push4 = git.push_back_to_origin
    H.stub(git, "push_back_to_origin", function(...)
      local ok, err, info = orig_push4(...)
      assert_true(run_main_in_process(fx4.iso_repo, { cmd = "resolve", run_dir = fx4.rdir, action = "abort" }))
      return ok, err, info
    end)
    local ok_m4, _, err_m4 = run_main_in_process(fx4.iso_repo, { cmd = "push-back", run_dir = fx4.rdir, skip_prompt = true })
    assert_eq(ok_m4, false, "manual push-back refuses marking done when aborted during push")
    assert_true(err_m4:find("aborted", 1, true) ~= nil, "error explains concurrent abort")
    local disk4 = assert(state.load(fx4.rdir))
    assert_eq(disk4.stage, "aborted", "manual post-push save MUST NOT overwrite concurrent abort with done")
    assert_eq(disk4.pushed_back, nil, "pushed_back not set on aborted run")
    assert_eq(disk4.landed_push_sha, sum_sha4, "landed_push_sha recorded")
    H.restore_stubs()

    -- Part D2: Manual push + concurrent non-blocking override during git push -> marks done AND preserves override!
    local tmp5 = H.tmpdir("wf-t5-r3-02-during-ovr")
    local fx5 = make_fixture(tmp5, "r302ov", { auto_push_back_on_complete = false })
    local acc5 = git.ref_sha(fx5.clone_dir, "refs/heads/" .. fx5.branch)
    local sum_rel5 = util.join_path(fx5.docs_dir, "03-summary.md")
    local sum_cache5 = util.join_path(fx5.rdir, "03-summary.md")
    util.atomic_write(util.join_path(fx5.clone_dir, sum_rel5), "# During Push Override\n\n未配置全量测试。\n")
    util.atomic_write(sum_cache5, "# During Push Override\n\n未配置全量测试。\n")
    assert(git.commit_files_in_clone(fx5.clone_dir, { sum_rel5 }, "docs: add summary"))
    fx5.st.acceptance = { status = "not_configured", ok = true, configured = false, branch_sha = acc5, at = util.now_iso() }
    fx5.st.summary_path = sum_cache5
    fx5.st.stage = "summary"
    assert_true(state.save(fx5.rdir, fx5.st))

    local orig_push5 = git.push_back_to_origin
    H.stub(git, "push_back_to_origin", function(...)
      local ok, err, info = orig_push5(...)
      local d5 = assert(state.load(fx5.rdir))
      d5.overrides.review = "codex_high"
      assert_true(state.save(fx5.rdir, d5, { is_control = true }))
      return ok, err, info
    end)
    local ok_m5, _, err_m5 = run_main_in_process(fx5.iso_repo, { cmd = "push-back", run_dir = fx5.rdir, skip_prompt = true })
    assert_true(ok_m5, "manual push-back succeeds on non-blocking concurrent override: " .. tostring(err_m5))
    local disk5 = assert(state.load(fx5.rdir))
    assert_eq(disk5.stage, "done", "marked done")
    assert_eq(disk5.pushed_back, true, "pushed_back=true")
    assert_eq(disk5.overrides.review, "codex_high", "concurrent override preserved instead of clobbered by stale snapshot")
    H.restore_stubs()

    -- Part D3: Auto push + concurrent new task added during git push -> preserves working stage & T2 instead of writing done!
    local tmp6 = H.tmpdir("wf-t5-r3-02-auto-newtask")
    local fx6 = make_fixture(tmp6, "r302nt", { auto_push_back_on_complete = true })
    util.atomic_write(util.join_path(fx6.info.cache_root, fx6.project, "project.toml"), 'test_cmd = "echo ok"\n')
    stub_daemon_panes()
    local orig_push6 = git.push_back_to_origin
    H.stub(git, "push_back_to_origin", function(...)
      local ok, err, info = orig_push6(...)
      local plan6 = util.join_path(fx6.rdir, "02-plan.json")
      assert_true(util.write_json(plan6, {
        work = fx6.work,
        tasks = {
          { id = "T1", title = "Task 1", description = "d1", complexity = "simple", depends_on = {}, owns = { "src/t1.lua" }, test_points = { "ok" }, accept_cmd = "true" },
          { id = "T2", title = "Added During Push", description = "d2", complexity = "simple", depends_on = { "T1" }, owns = { "src/t2.lua" }, test_points = { "ok" }, accept_cmd = "true" },
        },
      }))
      assert_true(run_main_in_process(fx6.iso_repo, { cmd = "load-plan", run_dir = fx6.rdir, plan_path = plan6 }))
      return ok, err, info
    end)
    local ctx6 = { cfg = fx6.cfg, st = assert(state.load(fx6.rdir)), rdir = fx6.rdir }
    daemon.reconcile_once(ctx6)
    finish_active_summary(ctx6, "# Auto New Task During Push\n")
    local disk6 = assert(state.load(fx6.rdir))
    assert_eq(disk6.stage, "working", "auto post-push save preserves working stage when T2 added during push")
    assert_eq(disk6.pushed_back, nil, "not marked pushed_back")
    assert_true(disk6.tasks.T2.status == "pending" or disk6.tasks.T2.status == "working", "newly added T2 preserved and resumed instead of finishing done (got " .. tostring(disk6.tasks.T2.status) .. ")")
    assert_true(delivery.is_full_commit_sha(disk6.landed_push_sha), "recorded landed_push_sha")
  end)

  -- 30. T5-R3-03: Conditional pre-push save refuses missing, unreadable, and corrupt state.json without rewriting or leaking write lock
  test("delivery_gate: conditional pre-push save refuses missing, unreadable, and corrupt state.json without rewriting or leaking write lock", function()
    local fault_modes = { "missing", "unreadable", "corrupt" }
    for _, mode in ipairs(fault_modes) do
      -- 30a: Auto push-back path
      local tmp_a = H.tmpdir("wf-t5-r3-03-auto-" .. mode)
      local fx_a = make_fixture(tmp_a, "r303a" .. mode:sub(1, 3), { auto_push_back_on_complete = true })
      util.atomic_write(util.join_path(fx_a.info.cache_root, fx_a.project, "project.toml"), 'test_cmd = "echo ok"\n')
      stub_daemon_panes()
      local push_a = 0
      local orig_push_a = git.push_back_to_origin
      H.stub(git, "push_back_to_origin", function(...)
        push_a = push_a + 1
        return orig_push_a(...)
      end)
      local ctx_a = { cfg = fx_a.cfg, st = assert(state.load(fx_a.rdir)), rdir = fx_a.rdir }
      daemon.reconcile_once(ctx_a)

      local sp_a = state.state_path(fx_a.rdir)
      local wlock_a = util.join_path(fx_a.rdir, ".state.wlock")
      local orig_save_a = state.save
      local injected_a = false
      H.stub(state, "save", function(rdir, st_arg, opts)
        if not injected_a and type(st_arg) == "table" and st_arg.pending_push_sha ~= nil then
          injected_a = true
          if mode == "missing" then
            os.remove(sp_a)
          elseif mode == "unreadable" then
            rex.exec({ "chmod", "000", sp_a })
          elseif mode == "corrupt" then
            util.write_file(sp_a, "{not valid json!!!")
          end
        end
        return orig_save_a(rdir, st_arg, opts)
      end)

      finish_active_summary(ctx_a, "# Fault Auto " .. mode .. "\n")
      assert_true(injected_a, "auto " .. mode .. ": fault injected before pre-push save")
      assert_eq(push_a, 0, "auto " .. mode .. ": git push MUST NOT run")
      assert_eq(origin_has_branch(fx_a.origin, fx_a.branch), false, "auto " .. mode .. ": origin untouched")
      assert_eq(util.file_exists(wlock_a), false, "auto " .. mode .. ": .state.wlock NOT leaked")
      if mode == "missing" then
        assert_eq(util.file_exists(sp_a), false, "auto missing: stale snapshot MUST NOT recreate deleted state.json")
      elseif mode == "corrupt" then
        assert_eq(util.read_file(sp_a), "{not valid json!!!", "auto corrupt: corrupt state.json NOT overwritten")
      elseif mode == "unreadable" then
        rex.exec({ "chmod", "644", sp_a })
      end
      H.restore_stubs()

      -- 30b: Manual wf push-back path
      local tmp_m = H.tmpdir("wf-t5-r3-03-man-" .. mode)
      local fx_m = make_fixture(tmp_m, "r303m" .. mode:sub(1, 3), { auto_push_back_on_complete = false })
      local acc_m = git.ref_sha(fx_m.clone_dir, "refs/heads/" .. fx_m.branch)
      local sum_rel_m = util.join_path(fx_m.docs_dir, "03-summary.md")
      local sum_cache_m = util.join_path(fx_m.rdir, "03-summary.md")
      util.atomic_write(util.join_path(fx_m.clone_dir, sum_rel_m), "# Fault Manual " .. mode .. "\n\n未配置全量测试。\n")
      util.atomic_write(sum_cache_m, "# Fault Manual " .. mode .. "\n\n未配置全量测试。\n")
      assert(git.commit_files_in_clone(fx_m.clone_dir, { sum_rel_m }, "docs: add summary"))
      fx_m.st.acceptance = { status = "not_configured", ok = true, configured = false, branch_sha = acc_m, at = util.now_iso() }
      fx_m.st.summary_path = sum_cache_m
      fx_m.st.stage = "summary"
      assert_true(state.save(fx_m.rdir, fx_m.st))

      local sp_m = state.state_path(fx_m.rdir)
      local wlock_m = util.join_path(fx_m.rdir, ".state.wlock")
      local push_m = 0
      local orig_push_m = git.push_back_to_origin
      H.stub(git, "push_back_to_origin", function(...)
        push_m = push_m + 1
        return orig_push_m(...)
      end)
      local orig_save_m = state.save
      local injected_m = false
      H.stub(state, "save", function(rdir, st_arg, opts)
        if not injected_m and type(st_arg) == "table" and st_arg.pending_push_sha ~= nil then
          injected_m = true
          if mode == "missing" then
            os.remove(sp_m)
          elseif mode == "unreadable" then
            rex.exec({ "chmod", "000", sp_m })
          elseif mode == "corrupt" then
            util.write_file(sp_m, "{corrupt json")
          end
        end
        return orig_save_m(rdir, st_arg, opts)
      end)

      local ok_m, _, err_m = run_main_in_process(fx_m.iso_repo, { cmd = "push-back", run_dir = fx_m.rdir, skip_prompt = true })
      assert_true(injected_m, "manual " .. mode .. ": fault injected")
      assert_eq(ok_m, false, "manual " .. mode .. ": push-back refused")
      assert_true(err_m:find("conditional state.save failed", 1, true) ~= nil, "manual " .. mode .. ": reports conditional save failure")
      assert_eq(push_m, 0, "manual " .. mode .. ": git push MUST NOT run")
      assert_eq(origin_has_branch(fx_m.origin, fx_m.branch), false, "manual " .. mode .. ": origin untouched")
      assert_eq(util.file_exists(wlock_m), false, "manual " .. mode .. ": .state.wlock NOT leaked")
      if mode == "missing" then
        assert_eq(util.file_exists(sp_m), false, "manual missing: state.json NOT recreated")
      elseif mode == "corrupt" then
        assert_eq(util.read_file(sp_m), "{corrupt json", "manual corrupt: corrupt state.json NOT overwritten")
      elseif mode == "unreadable" then
        rex.exec({ "chmod", "644", sp_m })
      end
      H.restore_stubs()
    end
  end)

  -- 31. T5-R3-04: Summary retry isolates stale Codex output file so failed attempt 1 output cannot satisfy empty attempt 2
  test("delivery_gate: summary retry isolates stale Codex output file so failed attempt 1 output cannot satisfy empty attempt 2", function()
    local tmp = H.tmpdir("wf-t5-r3-04")
    local fx = make_fixture(tmp, "r304", { auto_push_back_on_complete = true })
    util.atomic_write(util.join_path(fx.info.cache_root, fx.project, "project.toml"), 'test_cmd = "echo ok"\n')

    local spawned = stub_daemon_panes()
    local ctx = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
    daemon.reconcile_once(ctx)
    assert_eq(#spawned, 1, "spawned summary attempt 1")

    -- Locate attempt 1 run_rec and simulate Codex writing out-summary-r1.txt but exiting non-zero!
    local rec1 = nil
    for _, r in pairs(ctx.st.active_runs) do rec1 = r end
    assert_true(rec1 ~= nil, "attempt 1 active")
    rec1.tool = "codex"
    assert_true(type(rec1.out_file) == "string" and rec1.out_file ~= "", "attempt 1 has out_file")
    util.atomic_write(rec1.out_file, "# Stale Output From Failed Attempt 1\n")
    util.mkdir_p(util.dirname(rec1.log_path))
    util.atomic_write(rec1.log_path, '{"type":"thread.started","thread_id":"cx-1"}\n')
    util.write_json(rec1.meta_path, { status = "error", exit_code = 1, timed_out = false, interrupted = false })
    assert_true(state.save(fx.rdir, ctx.st))

    daemon.reconcile_once(ctx)
    assert_eq(#spawned, 2, "auto-retried summary attempt 2")

    local rec2 = nil
    for _, r in pairs(ctx.st.active_runs) do rec2 = r end
    assert_true(rec2 ~= nil, "attempt 2 active")
    assert_eq(rec2.attempt, 2, "attempt 2 recorded")
    assert_true(rec2.out_file ~= rec1.out_file, "attempt 2 uses isolated out_file distinct from attempt 1")
    assert_eq(util.file_exists(rec2.out_file), false, "attempt 2 out_file does not pre-exist")

    -- Attempt 2 exits 0 with only startup event and NO output file written!
    rec2.tool = "codex"
    util.mkdir_p(util.dirname(rec2.log_path))
    util.atomic_write(rec2.log_path, '{"type":"thread.started","thread_id":"cx-2"}\n')
    util.write_json(rec2.meta_path, { status = "done", exit_code = 0, timed_out = false, interrupted = false })
    assert_true(state.save(fx.rdir, ctx.st))

    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_human, true, "empty attempt 2 halts at gate")
    assert_eq(ctx.st.waiting_kind, "summary_failed", "halted at summary_failed instead of reusing stale attempt 1 output")
    assert_eq(ctx.st.summary_path, nil, "summary_path remains nil")
    assert_eq(util.file_exists(util.join_path(fx.rdir, "03-summary.md")), false, "cache 03-summary.md NOT created")
    assert_eq(origin_has_branch(fx.origin, fx.branch), false, "NOT pushed back")

    -- Manual wf resolve action=retry re-dispatches attempt 1 and archives/removes old out-summary-r1.txt!
    assert_true(run_main_in_process(fx.iso_repo, { cmd = "resolve", run_dir = fx.rdir, action = "retry" }))
    assert_true(util.file_exists(rec1.out_file), "stale attempt 1 out_file still on disk before manual retry")
    local ctx_ret = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
    daemon.reconcile_once(ctx_ret)
    assert_eq(util.file_exists(rec1.out_file), false, "manual retry archived/removed stale out-summary-r1.txt before spawning")
  end)

  -- 32. T5-R3-05: Push-back binds to verified st.origin_repo ignoring tampered origin URL/pushurl and refuses checked-out branch
  test("delivery_gate: push-back binds to verified st.origin_repo ignoring tampered origin URL/pushurl and refuses checked-out branch", function()
    -- 32a: Tampered remote.origin.url & remote.origin.pushurl pointing to decoy repo (auto push-back)
    local tmp1 = H.tmpdir("wf-t5-r3-05-auto")
    local fx1 = make_fixture(tmp1, "r305a", { auto_push_back_on_complete = true })
    local decoy1 = H.git_repo(util.join_path(tmp1, "decoy-repo-1"))
    util.atomic_write(util.join_path(fx1.info.cache_root, fx1.project, "project.toml"), 'test_cmd = "echo ok"\n')

    assert_true(rex.exec({ "git", "remote", "set-url", "origin", decoy1 }, { cwd = fx1.clone_dir }).ok)
    assert_true(rex.exec({ "git", "remote", "set-url", "--push", "origin", decoy1 }, { cwd = fx1.clone_dir }).ok)

    stub_daemon_panes()
    local ctx1 = { cfg = fx1.cfg, st = assert(state.load(fx1.rdir)), rdir = fx1.rdir }
    daemon.reconcile_once(ctx1)
    finish_active_summary(ctx1, "# Real Origin Auto Push\n")
    assert_eq(ctx1.st.stage, "done", "auto push-back completed")
    assert_eq(ctx1.st.pushed_back, true, "pushed_back=true")
    assert_true(origin_has_branch(fx1.origin, fx1.branch), "branch pushed to verified st.origin_repo")
    assert_eq(git.ref_sha(fx1.origin, "refs/heads/" .. fx1.branch), ctx1.st.pushed_sha, "origin_repo ref matches pushed_sha")
    assert_eq(origin_has_branch(decoy1, fx1.branch), false, "decoy repo MUST NOT receive branch")
    H.restore_stubs()

    -- 32b: Tampered remote.origin.url & pushurl (manual wf push-back)
    local tmp2 = H.tmpdir("wf-t5-r3-05-man")
    local fx2 = make_fixture(tmp2, "r305m", { auto_push_back_on_complete = false })
    local decoy2 = H.git_repo(util.join_path(tmp2, "decoy-repo-2"))
    local acc2 = git.ref_sha(fx2.clone_dir, "refs/heads/" .. fx2.branch)
    local sum_rel2 = util.join_path(fx2.docs_dir, "03-summary.md")
    local sum_cache2 = util.join_path(fx2.rdir, "03-summary.md")
    util.atomic_write(util.join_path(fx2.clone_dir, sum_rel2), "# Real Origin Manual Push\n\n未配置全量测试。\n")
    util.atomic_write(sum_cache2, "# Real Origin Manual Push\n\n未配置全量测试。\n")
    local sum_sha2 = assert(git.commit_files_in_clone(fx2.clone_dir, { sum_rel2 }, "docs: add summary"))
    fx2.st.acceptance = { status = "not_configured", ok = true, configured = false, branch_sha = acc2, at = util.now_iso() }
    fx2.st.summary_path = sum_cache2
    fx2.st.stage = "summary"
    assert_true(state.save(fx2.rdir, fx2.st))

    assert_true(rex.exec({ "git", "remote", "set-url", "origin", decoy2 }, { cwd = fx2.clone_dir }).ok)
    assert_true(rex.exec({ "git", "remote", "set-url", "--push", "origin", decoy2 }, { cwd = fx2.clone_dir }).ok)

    local ok_m2, res_m2, err_m2 = run_main_in_process(fx2.iso_repo, { cmd = "push-back", run_dir = fx2.rdir, skip_prompt = true })
    assert_true(ok_m2, "manual push-back succeeded to real origin_repo: " .. tostring(err_m2))
    assert_eq(res_m2.pushed_sha, sum_sha2, "reported exact pushed_sha")
    assert_eq(git.ref_sha(fx2.origin, "refs/heads/" .. fx2.branch), sum_sha2, "real origin_repo received exact target_sha")
    assert_eq(origin_has_branch(decoy2, fx2.branch), false, "decoy repo MUST NOT receive branch")

    -- 32c: Refuses pushing onto a branch currently checked out in origin_repo
    local tmp3 = H.tmpdir("wf-t5-r3-05-co")
    local fx3 = make_fixture(tmp3, "r305co", { auto_push_back_on_complete = false })
    assert_true(rex.exec({ "git", "checkout", "-b", fx3.branch }, { cwd = fx3.origin }).ok)
    local sha3 = git.ref_sha(fx3.clone_dir, "refs/heads/" .. fx3.branch)
    local pb_co, pb_co_err = git.push_back_to_origin(fx3.clone_dir, fx3.branch, sha3, fx3.origin)
    assert_eq(pb_co, nil, "refused pushing into branch currently checked out in origin_repo")
    assert_true(tostring(pb_co_err):find("currently checked out", 1, true) ~= nil, "error explains checked-out branch refusal")

    -- 32d: Post-push ref verification catches stubbed/false-positive pb_ok=true when origin_repo ref didn't update
    local tmp4 = H.tmpdir("wf-t5-r3-05-verify")
    local fx4 = make_fixture(tmp4, "r305vf", { auto_push_back_on_complete = false })
    local acc4 = git.ref_sha(fx4.clone_dir, "refs/heads/" .. fx4.branch)
    local sum_rel4 = util.join_path(fx4.docs_dir, "03-summary.md")
    local sum_cache4 = util.join_path(fx4.rdir, "03-summary.md")
    util.atomic_write(util.join_path(fx4.clone_dir, sum_rel4), "# Verify Origin Ref\n\n未配置全量测试。\n")
    util.atomic_write(sum_cache4, "# Verify Origin Ref\n\n未配置全量测试。\n")
    assert(git.commit_files_in_clone(fx4.clone_dir, { sum_rel4 }, "docs: add summary"))
    fx4.st.acceptance = { status = "not_configured", ok = true, configured = false, branch_sha = acc4, at = util.now_iso() }
    fx4.st.summary_path = sum_cache4
    fx4.st.stage = "summary"
    assert_true(state.save(fx4.rdir, fx4.st))

    H.stub(git, "push_back_to_origin", function() return true end) -- returns true without updating origin_repo!
    local ok_m4, _, err_m4 = run_main_in_process(fx4.iso_repo, { cmd = "push-back", run_dir = fx4.rdir, skip_prompt = true })
    assert_eq(ok_m4, false, "manual push-back refuses marking done when origin_repo ref does not match target_sha")
    assert_true(err_m4:find("verification failed", 1, true) ~= nil, "error reports origin_repo verification failure")
    local disk4 = assert(state.load(fx4.rdir))
    assert_true(disk4.stage ~= "done", "stage remains non-done")
    assert_eq(disk4.pending_push_sha, nil, "pending_push_sha cleaned up on failed verification")
  end)

  -- 33. T5-R3-06: Rejects delivery when branch 03-summary.md is replaced with non-empty text missing required audit disclosures
  test("delivery_gate: rejects delivery when branch 03-summary.md is replaced with non-empty text missing required audit disclosures", function()
    -- 33a: Accepted acceptance_failed + partial_delivery -> branch summary replaced with plain non-empty body
    local tmp = H.tmpdir("wf-t5-r3-06")
    local fx = make_fixture(tmp, "r306", { auto_push_back_on_complete = false }, {
      { id = "T1", title = "Done", description = "d1", complexity = "simple", depends_on = {}, owns = { "a.lua" }, test_points = { "ok" }, accept_cmd = "true", status = "done", round = 1 },
      { id = "T2", title = "Skipped", description = "d2", complexity = "simple", depends_on = {}, owns = { "b.lua" }, test_points = { "ok" }, accept_cmd = "true", status = "skipped", round = 1 },
    })
    util.atomic_write(util.join_path(fx.info.cache_root, fx.project, "project.toml"), 'test_cmd = "exit 7"\n')
    stub_daemon_panes()

    local ctx = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_kind, "partial_delivery", "halted at partial_delivery")
    assert_true(run_main_in_process(fx.iso_repo, { cmd = "resolve", run_dir = fx.rdir, action = "accept", reason = "ship T1" }))

    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_kind, "acceptance_failed", "halted at acceptance_failed")
    assert_true(run_main_in_process(fx.iso_repo, { cmd = "resolve", run_dir = fx.rdir, action = "accept", reason = "known env issue" }))

    daemon.reconcile_once(ctx)
    H.stub(rex.exec, "start", function() return { pid = 99990 } end)
    finish_active_summary(ctx, "# Initial Valid Summary\n")
    assert_eq(ctx.st.waiting_kind, "acceptance", "reached manual push-back wait with full audit disclosures")

    local st_good = assert(state.load(fx.rdir))
    assert_true(delivery.check(fx.cfg, fx.rdir, st_good), "deliverable before branch summary tamper")

    -- Commit a docs_dir-only edit replacing 03-summary.md with plain non-empty text lacking audit records (cache untouched!)
    local sum_rel = util.join_path(fx.docs_dir, "03-summary.md")
    util.atomic_write(util.join_path(fx.clone_dir, sum_rel), "# Clean Looking Summary\n\nAll good!\n")
    assert(git.commit_files_in_clone(fx.clone_dir, { sum_rel }, "docs: strip audit disclosures"))

    local ok_chk, reasons_chk, detail_chk = delivery.check(fx.cfg, fx.rdir, st_good)
    assert_eq(ok_chk, false, "delivery.check rejects branch 03-summary.md missing audit disclosures")
    assert_true(detail_chk.codes.summary_missing == true, "sets summary_missing")
    local joined_r = table.concat(reasons_chk, " ")
    assert_true(joined_r:find("审计披露", 1, true) ~= nil, "reason explains missing audit disclosures")
    assert_true(joined_r:find("partial_delivery", 1, true) ~= nil, "reason names partial_delivery record")
    assert_true(joined_r:find("acceptance_failed", 1, true) ~= nil, "reason names acceptance_failed record")

    local ok_pb, _, err_pb = run_main_in_process(fx.iso_repo, { cmd = "push-back", run_dir = fx.rdir, skip_prompt = true })
    assert_eq(ok_pb, false, "wf push-back refuses stripped branch summary")
    assert_true(err_pb:find("审计披露", 1, true) ~= nil, "push-back error explains missing audit disclosures")
    assert_eq(#delivery.list_pushable_runs(fx.cfg), 0, "menu excludes tampered run")
    assert_eq(origin_has_branch(fx.origin, fx.branch), false, "origin untouched")

    -- 33b: not_configured run where branch 03-summary.md omits '未配置全量测试' -> rejected
    local tmp2 = H.tmpdir("wf-t5-r3-06-nocfg")
    local fx2 = make_fixture(tmp2, "r306nc", { auto_push_back_on_complete = false })
    local acc2 = git.ref_sha(fx2.clone_dir, "refs/heads/" .. fx2.branch)
    local sum_rel2 = util.join_path(fx2.docs_dir, "03-summary.md")
    local sum_cache2 = util.join_path(fx2.rdir, "03-summary.md")
    util.atomic_write(util.join_path(fx2.clone_dir, sum_rel2), "# Plain Non-Empty Summary\n")
    util.atomic_write(sum_cache2, "# Valid Cache Summary\n\n未配置全量测试。\n")
    assert(git.commit_files_in_clone(fx2.clone_dir, { sum_rel2 }, "docs: add summary without disclosure"))
    fx2.st.acceptance = { status = "not_configured", ok = true, configured = false, branch_sha = acc2, at = util.now_iso() }
    fx2.st.summary_path = sum_cache2
    fx2.st.stage = "summary"
    assert_true(state.save(fx2.rdir, fx2.st))

    local ok_nc, reasons_nc, det_nc = delivery.check(fx2.cfg, fx2.rdir, fx2.st)
    assert_eq(ok_nc, false, "rejects not_configured branch summary omitting 未配置全量测试")
    assert_true(det_nc.codes.summary_missing == true, "sets summary_missing for omitted 未配置全量测试")
    assert_true(table.concat(reasons_nc, " "):find("未配置全量测试", 1, true) ~= nil, "reason names 未配置全量测试")
  end)

  -- 34. T5-R3-07: Broken symlink, unreadable project.toml, and probe failure fail config loading and halt at acceptance_failed
  test("delivery_gate: broken symlink, unreadable project.toml, and probe failure halt at acceptance_failed instead of not_configured", function()
    -- 34a: Broken symlink at project.toml
    local tmp1 = H.tmpdir("wf-t5-r3-07-symlink")
    local fx1 = make_fixture(tmp1, "r307sym", { auto_push_back_on_complete = true })
    local ptoml1 = util.join_path(fx1.info.cache_root, fx1.project, "project.toml")
    assert_true(rex.exec({ "ln", "-s", "/nonexistent/target/project.toml", ptoml1 }).ok)

    local pcfg1, perr1 = config.load_project_config(fx1.cfg, fx1.project)
    assert_eq(pcfg1, nil, "broken symlink project.toml MUST return nil config")
    assert_true(tostring(perr1):find("BROKEN_SYMLINK", 1, true) ~= nil, "error identifies broken symlink")

    local spawned1 = stub_daemon_panes()
    local ctx1 = { cfg = fx1.cfg, st = assert(state.load(fx1.rdir)), rdir = fx1.rdir }
    daemon.reconcile_once(ctx1)
    assert_eq(ctx1.st.waiting_human, true, "broken symlink halts daemon")
    assert_eq(ctx1.st.waiting_kind, "acceptance_failed", "halted at acceptance_failed")
    assert_eq(ctx1.st.acceptance.status, "config_error", "acceptance.status is config_error")
    assert_eq(ctx1.st.acceptance.ok, false, "acceptance.ok is false")
    assert_eq(#spawned1, 0, "summary NOT spawned")
    assert_eq(origin_has_branch(fx1.origin, fx1.branch), false, "origin NOT pushed")
    H.restore_stubs()

    -- 34b: Unreadable project.toml (chmod 000)
    local tmp2 = H.tmpdir("wf-t5-r3-07-perm")
    local fx2 = make_fixture(tmp2, "r307prm", { auto_push_back_on_complete = true })
    local ptoml2 = util.join_path(fx2.info.cache_root, fx2.project, "project.toml")
    util.atomic_write(ptoml2, 'test_cmd = "echo ok"\n')
    assert_true(rex.exec({ "chmod", "000", ptoml2 }).ok)

    local pcfg2, perr2 = config.load_project_config(fx2.cfg, fx2.project)
    assert_eq(pcfg2, nil, "unreadable project.toml MUST return nil config")
    assert_true(tostring(perr2):find("failed to read", 1, true) ~= nil, "error reports read failure")

    local spawned2 = stub_daemon_panes()
    local ctx2 = { cfg = fx2.cfg, st = assert(state.load(fx2.rdir)), rdir = fx2.rdir }
    daemon.reconcile_once(ctx2)
    assert_eq(ctx2.st.waiting_human, true, "unreadable project.toml halts daemon")
    assert_eq(ctx2.st.waiting_kind, "acceptance_failed", "halted at acceptance_failed")
    assert_eq(ctx2.st.acceptance.status, "config_error", "acceptance.status is config_error")
    assert_eq(#spawned2, 0, "summary NOT spawned")
    assert_eq(origin_has_branch(fx2.origin, fx2.branch), false, "origin NOT pushed")
    rex.exec({ "chmod", "644", ptoml2 })
    H.restore_stubs()

    -- 34c: Probe execution failure when project.toml is unreadable/missing MUST return config error (not not_configured)
    local tmp3 = H.tmpdir("wf-t5-r3-07-probe")
    local fx3 = make_fixture(tmp3, "r307prb", { auto_push_back_on_complete = true })
    local orig_exec = rex.exec
    H.stub(rex, "exec", function(argv, opts)
      if type(argv) == "table" and argv[4] == "wf-cfg-probe" then
        return nil, "simulated probe exec failure"
      end
      return orig_exec(argv, opts)
    end)
    local pcfg3, perr3 = config.load_project_config(fx3.cfg, fx3.project)
    assert_eq(pcfg3, nil, "probe failure MUST return nil config")
    assert_true(tostring(perr3):find("failed to verify", 1, true) ~= nil, "error reports probe verification failure")
  end)

  -- 35. T5-R3-08: Partial delivery uses accurate done/skipped copy in manual acceptance wait, Discuss brief, and Rex fallback popups
  test("delivery_gate: partial delivery uses accurate done/skipped copy in manual acceptance wait, Discuss brief, and Rex fallback popups", function()
    local tmp = H.tmpdir("wf-t5-r3-08")
    local fx = make_fixture(tmp, "r308", {
      auto_push_back_on_complete = false,
      notify_conductor_on_gate = true,
      auto_prompt_on_complete = true,
    }, {
      { id = "T1", title = "Done Task", description = "d1", complexity = "simple", depends_on = {}, owns = { "a.lua" }, test_points = { "ok" }, accept_cmd = "true", status = "done", round = 1 },
      { id = "T2", title = "Skipped Task", description = "d2", complexity = "simple", depends_on = {}, owns = { "b.lua" }, test_points = { "ok" }, accept_cmd = "true", status = "skipped", round = 1 },
    })
    util.atomic_write(util.join_path(fx.info.cache_root, fx.project, "project.toml"), 'test_cmd = "echo ok"\n')
    stub_daemon_panes()

    -- Stub rex.exec.start BEFORE the first reconcile_once (T5-R3-01) so offline test never touches real Rex,
    -- and record every popup launch to verify single deduplicated alerts (T5-R3-08).
    local started_popups = {}
    H.stub(rex.exec, "start", function(argv)
      started_popups[#started_popups + 1] = util.deepcopy(argv)
      return { pid = 99990 + #started_popups }
    end)

    -- Accept partial_delivery and run through summary into manual acceptance wait
    local ctx = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_kind, "partial_delivery", "hit partial_delivery")
    assert_eq(#started_popups, 1, "partial_delivery fired exactly 1 fallback gate alert")
    assert_eq(started_popups[1][3], "wf_gate_alert", "partial_delivery launched wf_gate_alert")
    assert_true(run_main_in_process(fx.iso_repo, { cmd = "resolve", run_dir = fx.rdir, action = "accept", reason = "ship partial" }))
    daemon.reconcile_once(ctx)
    finish_active_summary(ctx, "# Partial Delivery Summary\n")

    assert_eq(ctx.st.waiting_kind, "acceptance", "entered manual push-back acceptance wait")
    assert_eq(#started_popups, 2, "entering acceptance with Discuss unavailable fired exactly 1 popup (no duplicate wf_gate_alert)")
    assert_eq(started_popups[2][3], "wf_acceptance_prompt", "acceptance wait launched wf_acceptance_prompt once")

    -- Simulate daemon restart while parked at acceptance wait: 0 duplicate popups!
    local restarted_ctx = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
    daemon.reconcile_once(restarted_ctx)
    assert_eq(#started_popups, 2, "daemon restart at acceptance wait fires 0 duplicate popups")
    assert_true(ctx.st.waiting_reason:find("Partial delivery", 1, true) ~= nil, "waiting_reason says Partial delivery")
    assert_true(ctx.st.waiting_reason:find("1/2 done", 1, true) ~= nil, "waiting_reason shows 1/2 done")
    assert_true(ctx.st.waiting_reason:find("T2", 1, true) ~= nil, "waiting_reason lists skipped T2")
    assert_eq(ctx.st.waiting_reason:find("All tasks completed", 1, true), nil, "waiting_reason does NOT falsely say All tasks completed")

    -- Check Discuss waiting_kind == "acceptance" brief & message
    ctx.st.last_conductor_notify_key = nil
    ctx.st.conductor_notify_state = nil
    ctx.st.last_fallback_alert_key = nil
    local sent_msgs = {}
    H.stub(rexc, "block_exists", function() return true end)
    H.stub(rexc, "process", function() return { child = "claude" } end)
    H.stub(rexc, "program_status", function() return {} end)
    H.stub(rexc, "capture", function() return "" end)
    H.stub(rex.exec, "start", function(argv)
      if type(argv) == "table" and argv[4] == "wf-notify-conductor" and type(argv[8]) == "string" then
        sent_msgs[#sent_msgs + 1] = argv[8]
      end
      return { pid = 99992 }
    end)
    handoff.notify_conductor_if_needed(fx.cfg, fx.rdir, ctx.st)
    local brief = assert(util.read_file(util.join_path(handoff.handoff_dir(fx.rdir), "latest-gate.md")))
    assert_true(brief:find("部分交付", 1, true) ~= nil, "Discuss brief indicates 部分交付")
    assert_true(brief:find("1/2", 1, true) ~= nil, "Discuss brief shows 1/2 count")
    assert_true(brief:find("T2", 1, true) ~= nil, "Discuss brief names skipped T2")
    assert_true(#sent_msgs >= 1, "sent message to Discuss")
    assert_true(sent_msgs[1]:find("部分交付", 1, true) ~= nil, "Discuss message indicates 部分交付")
    assert_true(sent_msgs[1]:find("T2", 1, true) ~= nil, "Discuss message names skipped T2")
    assert_eq(sent_msgs[1]:find("全部子任务已合流", 1, true), nil, "Discuss message does NOT falsely claim 全部子任务已合流")

    -- Check Rex fallback popups (wf_acceptance_prompt & wf_gate_alert when done)
    local registered_actions = {}
    local picked_title = nil
    H.stub(rex, "action", function(def) registered_actions[def.name] = def.run end)
    H.stub(rex, "ui", {
      pick = function(opts)
        picked_title = opts.title
        return nil
      end,
      input = function() return nil end,
    })
    H.stub(config, "load_models", function() return fx.cfg end)
    local init_chunk = assert(loadfile(util.join_path(H.REPO_ROOT, "rex", "init.lua")))
    assert_true(pcall(init_chunk), "rex/init.lua loaded")

    picked_title = nil
    registered_actions.wf_acceptance_prompt({}, { run_dir = fx.rdir })
    assert_true(type(picked_title) == "string" and picked_title:find("partial delivery", 1, true) ~= nil, "wf_acceptance_prompt title notes partial delivery")
    assert_true(picked_title:find("1/2 done", 1, true) ~= nil and picked_title:find("T2", 1, true) ~= nil, "wf_acceptance_prompt shows 1/2 done and T2")

    -- Push back so stage == "done", then check wf_gate_alert fallback completion popup title
    assert_true(run_main_in_process(fx.iso_repo, { cmd = "push-back", run_dir = fx.rdir, skip_prompt = true }))
    picked_title = nil
    registered_actions.wf_gate_alert({}, { run_dir = fx.rdir })
    assert_true(type(picked_title) == "string" and picked_title:find("部分交付已完成并推回原仓库", 1, true) ~= nil, "wf_gate_alert done popup indicates 部分交付")
    assert_true(picked_title:find("1/2", 1, true) ~= nil and picked_title:find("T2", 1, true) ~= nil, "wf_gate_alert done popup shows 1/2 and T2")
    assert_eq(picked_title:find("已全部完成并推回原仓库", 1, true), nil, "wf_gate_alert done popup does NOT falsely say 已全部完成并推回原仓库")
  end)

  -- 36. T5-R3-02: Concurrent abort between reconcile_once initial load and handle_run_finished / handle_summary_done preserves aborted and prevents push-back
  test("delivery_gate: concurrent abort before handle_run_finished or handle_summary_done save preserves aborted without pushing", function()
    -- 36a: Abort injected between reconcile_once's first state.load and handle_run_finished's state.load
    local tmp1 = H.tmpdir("wf-t5-r3-02-abort-between-loads")
    local fx1 = make_fixture(tmp1, "r302ab1", { auto_push_back_on_complete = true })
    util.atomic_write(util.join_path(fx1.info.cache_root, fx1.project, "project.toml"), 'test_cmd = "echo ok"\n')
    stub_daemon_panes()

    local ctx1 = { cfg = fx1.cfg, st = assert(state.load(fx1.rdir)), rdir = fx1.rdir }
    daemon.reconcile_once(ctx1)

    local rec1 = nil
    for _, v in pairs(ctx1.st.active_runs or {}) do
      if v and v.phase == "summary" then rec1 = v; break end
    end
    assert_true(rec1 ~= nil, "active summary run present")
    util.mkdir_p(util.dirname(rec1.log_path))
    util.atomic_write(rec1.log_path, "# Summary That Must Be Ignored After Abort\n")
    util.write_json(rec1.meta_path, { status = "done", exit_code = 0, timed_out = false, interrupted = false, ended_at = os.time() }, false)

    local orig_load1 = state.load
    local load_calls1 = 0
    local injected_abort1 = false
    H.stub(state, "load", function(rdir_arg)
      load_calls1 = load_calls1 + 1
      if load_calls1 == 2 and rdir_arg == fx1.rdir and not injected_abort1 then
        injected_abort1 = true
        -- Temporarily restore state.load while main.lua executes real `resolve action=abort`
        local cur_stub = state.load
        state.load = orig_load1
        local ok_ab, _, err_ab = run_main_in_process(fx1.iso_repo, { cmd = "resolve", run_dir = fx1.rdir, action = "abort" })
        state.load = cur_stub
        assert_true(ok_ab, "concurrent abort succeeded: " .. tostring(err_ab))
      end
      return orig_load1(rdir_arg)
    end)

    daemon.reconcile_once(ctx1)
    H.stub(state, "load", orig_load1)
    assert_true(injected_abort1, "abort injected between reconcile_once load and handle_run_finished load")
    local disk1 = assert(state.load(fx1.rdir))
    assert_eq(disk1.stage, "aborted", "aborted stage preserved on disk")
    assert_eq(disk1.pushed_back, nil, "not marked pushed_back")
    assert_eq(origin_has_branch(fx1.origin, fx1.branch), false, "origin_repo has NO new branch after concurrent abort")
    H.restore_stubs()

    -- 36b: Abort injected during git.commit_files_in_clone right before handle_summary_done archives state
    local tmp2 = H.tmpdir("wf-t5-r3-02-abort-during-commit")
    local fx2 = make_fixture(tmp2, "r302ab2", { auto_push_back_on_complete = true })
    util.atomic_write(util.join_path(fx2.info.cache_root, fx2.project, "project.toml"), 'test_cmd = "echo ok"\n')
    stub_daemon_panes()

    local ctx2 = { cfg = fx2.cfg, st = assert(state.load(fx2.rdir)), rdir = fx2.rdir }
    daemon.reconcile_once(ctx2)

    local orig_commit = git.commit_files_in_clone
    local injected_abort2 = false
    H.stub(git, "commit_files_in_clone", function(...)
      local csha, cerr = orig_commit(...)
      if not injected_abort2 then
        injected_abort2 = true
        local ok_ab, _, err_ab = run_main_in_process(fx2.iso_repo, { cmd = "resolve", run_dir = fx2.rdir, action = "abort" })
        assert_true(ok_ab, "abort during summary commit succeeded: " .. tostring(err_ab))
      end
      return csha, cerr
    end)

    finish_active_summary(ctx2, "# Summary Interrupted By Abort\n")
    assert_true(injected_abort2, "abort injected right before summary archive save")
    local disk2 = assert(state.load(fx2.rdir))
    assert_eq(disk2.stage, "aborted", "aborted preserved when injected right before summary archive save")
    assert_eq(disk2.pushed_back, nil, "not marked pushed_back")
    assert_eq(origin_has_branch(fx2.origin, fx2.branch), false, "origin_repo has NO new branch")
  end)

  -- 37. T5-R3-03: Crash after pending_push_sha reservation before git push lands recovers safely for both daemon and manual paths
  test("delivery_gate: crash after pending_push_sha save before git push lands recovers cleanly on restart and manual retry", function()
    -- 37a: Auto daemon crashes right after persisting pending_push_sha, before git.push_back_to_origin runs
    local tmp1 = H.tmpdir("wf-t5-r3-03-auto")
    local fx1 = make_fixture(tmp1, "r303auto", { auto_push_back_on_complete = true })
    util.atomic_write(util.join_path(fx1.info.cache_root, fx1.project, "project.toml"), 'test_cmd = "echo ok"\n')
    stub_daemon_panes()

    local crashed_pid = 888777
    local live_pids = { [crashed_pid] = true, [999111] = true }
    H.stub(delivery, "current_pid", function() return crashed_pid end)
    H.stub(util, "is_pid_alive", function(p) return live_pids[tonumber(p)] == true end)

    local orig_push1 = git.push_back_to_origin
    local push_calls1 = 0
    local crash_before_push1 = true
    H.stub(git, "push_back_to_origin", function(...)
      if crash_before_push1 then
        error("SIMULATED_PROCESS_CRASH_BEFORE_GIT_PUSH", 0)
      end
      push_calls1 = push_calls1 + 1
      return orig_push1(...)
    end)

    local ctx1 = { cfg = fx1.cfg, st = assert(state.load(fx1.rdir)), rdir = fx1.rdir }
    daemon.reconcile_once(ctx1)
    local ok_crash1, crash_err1 = pcall(finish_active_summary, ctx1, "# Summary Pre-Push Crash\n")
    assert_eq(ok_crash1, false, "simulated crash interrupted daemon right before git push")
    assert_true(tostring(crash_err1):find("SIMULATED_PROCESS_CRASH_BEFORE_GIT_PUSH", 1, true) ~= nil, "saw simulated crash")
    assert_eq(origin_has_branch(fx1.origin, fx1.branch), false, "origin has NOT received branch before crash")
    local disk_mid1 = assert(state.load(fx1.rdir))
    assert_true(delivery.is_full_commit_sha(disk_mid1.pending_push_sha), "pending_push_sha persisted on disk")
    assert_eq(disk_mid1.pending_push_owner.pid, crashed_pid, "pending_push_owner recorded crashed pid")

    -- While crashed_pid is still marked alive, concurrent daemon tick / push-back respects push_in_progress and does NOT stall!
    crash_before_push1 = false
    local ctx_while_live = { cfg = fx1.cfg, st = assert(state.load(fx1.rdir)), rdir = fx1.rdir }
    daemon.reconcile_once(ctx_while_live)
    assert_eq(ctx_while_live.st.waiting_human, false, "live push owner does NOT trigger stalled watchdog")
    assert_eq(push_calls1, 0, "does not duplicate push while owner pid is still alive")
    local ok_pb_live, _, err_pb_live = run_main_in_process(fx1.iso_repo, { cmd = "push-back", run_dir = fx1.rdir, skip_prompt = true })
    assert_eq(ok_pb_live, false, "manual push-back refuses while live owner pid is active")
    assert_true(err_pb_live:find("进行中", 1, true) ~= nil, "explains active push in progress")

    -- Once crashed_pid has exited, restarted daemon releases stale reservation, re-verifies, pushes once, and completes done!
    live_pids[crashed_pid] = false
    H.stub(delivery, "current_pid", function() return 999111 end)
    local ctx_recovered1 = { cfg = fx1.cfg, st = assert(state.load(fx1.rdir)), rdir = fx1.rdir }
    daemon.reconcile_once(ctx_recovered1)
    assert_eq(ctx_recovered1.st.stage, "done", "recovered daemon completed done")
    assert_eq(ctx_recovered1.st.pushed_back, true, "pushed_back=true after stale reservation recovery")
    assert_eq(ctx_recovered1.st.pending_push_sha, nil, "stale pending_push_sha cleared")
    assert_eq(ctx_recovered1.st.pending_push_owner, nil, "stale pending_push_owner cleared")
    assert_eq(push_calls1, 1, "git push executed exactly once after recovery")
    assert_true(origin_has_branch(fx1.origin, fx1.branch), "origin received branch after recovery")
    H.restore_stubs()

    -- 37b: Manual wf push-back crashes right after persisting pending_push_sha, before git push runs
    local tmp2 = H.tmpdir("wf-t5-r3-03-manual")
    local fx2 = make_fixture(tmp2, "r303man", { auto_push_back_on_complete = false })
    util.atomic_write(util.join_path(fx2.info.cache_root, fx2.project, "project.toml"), 'test_cmd = "echo ok"\n')
    stub_daemon_panes()

    local ctx2 = { cfg = fx2.cfg, st = assert(state.load(fx2.rdir)), rdir = fx2.rdir }
    daemon.reconcile_once(ctx2)
    finish_active_summary(ctx2, "# Manual Pre-Push Crash Summary\n")
    assert_eq(ctx2.st.waiting_kind, "acceptance", "parked at acceptance wait")

    local crashed_man_pid = 777666
    local live_pids2 = { [crashed_man_pid] = true, [777888] = true }
    H.stub(delivery, "current_pid", function() return crashed_man_pid end)
    H.stub(util, "is_pid_alive", function(p) return live_pids2[tonumber(p)] == true end)

    local orig_push2 = git.push_back_to_origin
    local push_calls2 = 0
    local crash_before_push2 = true
    H.stub(git, "push_back_to_origin", function(...)
      if crash_before_push2 then
        error("SIMULATED_MANUAL_CRASH_BEFORE_PUSH", 0)
      end
      push_calls2 = push_calls2 + 1
      return orig_push2(...)
    end)

    local ok_m1, _, err_m1 = run_main_in_process(fx2.iso_repo, { cmd = "push-back", run_dir = fx2.rdir, skip_prompt = true })
    assert_eq(ok_m1, false, "manual push crashed before git push")
    assert_true(err_m1:find("SIMULATED_MANUAL_CRASH_BEFORE_PUSH", 1, true) ~= nil, "saw simulated manual crash")
    assert_eq(origin_has_branch(fx2.origin, fx2.branch), false, "origin untouched before crash")
    local disk_mid2 = assert(state.load(fx2.rdir))
    assert_true(delivery.is_full_commit_sha(disk_mid2.pending_push_sha), "manual pending_push_sha left on disk")

    -- Simulate old manual process exited, AND temporarily freeze run to confirm refused push-back does NOT mutate state!
    live_pids2[crashed_man_pid] = false
    crash_before_push2 = false
    H.stub(delivery, "current_pid", function() return 777888 end)
    disk_mid2.freeze_dispatch = true
    disk_mid2.freeze_reason = "frozen while stale reservation present"
    assert_true(state.save(fx2.rdir, disk_mid2, { is_control = true }))
    local raw_frozen_stale = assert(util.read_file(state.state_path(fx2.rdir)))
    local ok_m_fr, _, err_m_fr = run_main_in_process(fx2.iso_repo, { cmd = "push-back", run_dir = fx2.rdir, skip_prompt = true })
    assert_eq(ok_m_fr, false, "manual push-back refuses frozen run with stale reservation")
    assert_true(err_m_fr:find("冻结", 1, true) ~= nil, "reports freeze reason")
    assert_eq(assert(util.read_file(state.state_path(fx2.rdir))), raw_frozen_stale, "F018: refused push-back with stale reservation leaves state.json byte-for-byte unchanged")

    -- Unfreeze and retry manual push-back -> safely replaces stale reservation, pushes once, marks done!
    assert_true(run_main_in_process(fx2.iso_repo, { cmd = "resolve", run_dir = fx2.rdir, action = "unfreeze" }))
    local ok_m2, res_m2, err_m2 = run_main_in_process(fx2.iso_repo, { cmd = "push-back", run_dir = fx2.rdir, skip_prompt = true })
    assert_true(ok_m2, "manual push-back recovered stale reservation: " .. tostring(err_m2))
    assert_eq(res_m2.ok, true, "manual push-back ok")
    assert_eq(push_calls2, 1, "manual push executed once")
    local disk_done2 = assert(state.load(fx2.rdir))
    assert_eq(disk_done2.stage, "done", "stage is done")
    assert_eq(disk_done2.pushed_back, true, "pushed_back is true")
    assert_eq(disk_done2.pending_push_sha, nil, "pending_push_sha cleared")
    assert_eq(disk_done2.pending_push_owner, nil, "pending_push_owner cleared")
    assert_true(origin_has_branch(fx2.origin, fx2.branch), "origin received branch")
  end)

  -- 38. T5-R3-05: Missing or corrupt state.json before summary archive stops without recreating, overwriting, or pushing
  test("delivery_gate: missing or corrupt state.json before summary completion stops without recreating, overwriting, or pushing", function()
    -- 38a: state.json deleted right before summary completes
    local tmp1 = H.tmpdir("wf-t5-r3-05-deleted")
    local fx1 = make_fixture(tmp1, "r305del", { auto_push_back_on_complete = true })
    util.atomic_write(util.join_path(fx1.info.cache_root, fx1.project, "project.toml"), 'test_cmd = "echo ok"\n')
    stub_daemon_panes()

    local ctx1 = { cfg = fx1.cfg, st = assert(state.load(fx1.rdir)), rdir = fx1.rdir }
    daemon.reconcile_once(ctx1)
    local sp1 = state.state_path(fx1.rdir)
    assert_true(os.remove(sp1) ~= nil, "deleted state.json before summary completes")
    finish_active_summary(ctx1, "# Summary With Deleted State\n")
    assert_eq(util.file_exists(sp1), false, "deleted state.json MUST NOT be recreated from stale memory")
    assert_eq(origin_has_branch(fx1.origin, fx1.branch), false, "origin_repo MUST NOT be pushed when state.json is missing")
    H.restore_stubs()

    -- 38b: state.json corrupted during git.commit_files_in_clone (right before handle_summary_done saves!)
    local tmp2 = H.tmpdir("wf-t5-r3-05-corrupt-mid-summary")
    local fx2 = make_fixture(tmp2, "r305cor", { auto_push_back_on_complete = true })
    util.atomic_write(util.join_path(fx2.info.cache_root, fx2.project, "project.toml"), 'test_cmd = "echo ok"\n')
    stub_daemon_panes()

    local ctx2 = { cfg = fx2.cfg, st = assert(state.load(fx2.rdir)), rdir = fx2.rdir }
    daemon.reconcile_once(ctx2)
    local sp2 = state.state_path(fx2.rdir)
    local corrupt_payload = "{corrupt-mid-summary"
    local orig_commit2 = git.commit_files_in_clone
    local corrupted2 = false
    H.stub(git, "commit_files_in_clone", function(...)
      local csha, cerr = orig_commit2(...)
      if not corrupted2 then
        corrupted2 = true
        util.atomic_write(sp2, corrupt_payload)
      end
      return csha, cerr
    end)

    finish_active_summary(ctx2, "# Summary With Corrupt State\n")
    assert_true(corrupted2, "corrupted state.json right before summary archive save")
    assert_eq(util.read_file(sp2), corrupt_payload, "corrupt state.json MUST NOT be overwritten with stale memory")
    assert_eq(origin_has_branch(fx2.origin, fx2.branch), false, "origin_repo MUST NOT be pushed when state.json is corrupt")
  end)

  -- 39. T5-R3-06: Concurrent abort or freeze during failing git.push_back_to_origin is preserved without entering acceptance wait
  test("delivery_gate: concurrent abort or freeze during failing auto push-back preserves control state without acceptance prompt", function()
    -- 39a: Abort injected inside failing git.push_back_to_origin
    local tmp1 = H.tmpdir("wf-t5-r3-06-abort")
    local fx1 = make_fixture(tmp1, "r306ab", {
      auto_push_back_on_complete = true,
      auto_prompt_on_complete = true,
      notify_conductor_on_gate = true,
    })
    util.atomic_write(util.join_path(fx1.info.cache_root, fx1.project, "project.toml"), 'test_cmd = "echo ok"\n')
    stub_daemon_panes()

    local popups1 = {}
    H.stub(rex.exec, "start", function(argv)
      popups1[#popups1 + 1] = util.deepcopy(argv)
      return { pid = 91000 + #popups1 }
    end)

    local ctx1 = { cfg = fx1.cfg, st = assert(state.load(fx1.rdir)), rdir = fx1.rdir }
    daemon.reconcile_once(ctx1)

    local injected1 = false
    H.stub(git, "push_back_to_origin", function()
      injected1 = true
      local ok_ab, _, err_ab = run_main_in_process(fx1.iso_repo, { cmd = "resolve", run_dir = fx1.rdir, action = "abort" })
      assert_true(ok_ab, "concurrent abort inside push succeeded: " .. tostring(err_ab))
      return nil, "simulated push failure"
    end)

    finish_active_summary(ctx1, "# Summary Push Fail After Abort\n")
    assert_true(injected1, "abort injected during git.push_back_to_origin")
    local disk1 = assert(state.load(fx1.rdir))
    assert_eq(disk1.stage, "aborted", "aborted stage preserved on disk after push failure")
    assert_eq(disk1.waiting_human, false, "NOT put into waiting_human=true")
    assert_eq(disk1.waiting_kind, nil, "waiting_kind NOT overwritten to acceptance")
    assert_eq(disk1.pending_push_sha, nil, "pending_push_sha cleaned up")
    assert_eq(#popups1, 0, "ZERO acceptance popups fired after concurrent abort")
    assert_eq(origin_has_branch(fx1.origin, fx1.branch), false, "origin untouched")
    H.restore_stubs()

    -- 39b: CR freeze injected inside failing git.push_back_to_origin
    local tmp2 = H.tmpdir("wf-t5-r3-06-freeze")
    local fx2 = make_fixture(tmp2, "r306fr", {
      auto_push_back_on_complete = true,
      auto_prompt_on_complete = true,
      notify_conductor_on_gate = true,
    })
    util.atomic_write(util.join_path(fx2.info.cache_root, fx2.project, "project.toml"), 'test_cmd = "echo ok"\n')
    stub_daemon_panes()

    local popups2 = {}
    H.stub(rex.exec, "start", function(argv)
      popups2[#popups2 + 1] = util.deepcopy(argv)
      return { pid = 92000 + #popups2 }
    end)

    local ctx2 = { cfg = fx2.cfg, st = assert(state.load(fx2.rdir)), rdir = fx2.rdir }
    daemon.reconcile_once(ctx2)

    local injected2 = false
    H.stub(git, "push_back_to_origin", function()
      injected2 = true
      local ok_cr, _, err_cr = run_main_in_process(fx2.iso_repo, { cmd = "cr", run_dir = fx2.rdir, reason = "freeze during failing push" })
      assert_true(ok_cr, "concurrent CR inside push succeeded: " .. tostring(err_cr))
      return nil, "simulated push failure"
    end)

    finish_active_summary(ctx2, "# Summary Push Fail After Freeze\n")
    assert_true(injected2, "CR freeze injected during git.push_back_to_origin")
    local disk2 = assert(state.load(fx2.rdir))
    assert_eq(disk2.freeze_dispatch, true, "freeze_dispatch preserved on disk")
    assert_eq(disk2.waiting_kind, "spec_change", "spec_change gate preserved (NOT overwritten to acceptance)")
    assert_eq(disk2.pending_push_sha, nil, "pending_push_sha cleaned up")
    for _, p in ipairs(popups2) do
      assert_true(p[3] ~= "wf_acceptance_prompt", "MUST NOT pop wf_acceptance_prompt when frozen")
    end
  end)

  -- 40. T5-R3-07: Branch 03-summary.md replaced by a dangling symlink (mode 120000) is rejected for both manual and auto push-back
  test("delivery_gate: rejects branch 03-summary.md symlink (mode 120000) for both manual and auto push-back", function()
    local tmp = H.tmpdir("wf-t5-r3-07-symlink-summary")
    local fx = make_fixture(tmp, "r307sym", { auto_push_back_on_complete = true })
    util.atomic_write(util.join_path(fx.info.cache_root, fx.project, "project.toml"), 'test_cmd = "echo ok"\n')

    local acc_sha = git.ref_sha(fx.clone_dir, "refs/heads/" .. fx.branch)
    local sum_rel = util.join_path(fx.docs_dir, "03-summary.md")
    local sum_abs = util.join_path(fx.clone_dir, sum_rel)
    local sum_cache = util.join_path(fx.rdir, "03-summary.md")
    util.atomic_write(sum_cache, "# Valid Cached Summary\n\nAll tests passed.\n")

    -- Commit a dangling symlink at docs/<work>/03-summary.md (inside docs_dir, blob object with mode 120000!)
    os.remove(sum_abs)
    assert_true(rex.exec({ "ln", "-s", "/nonexistent/dangling-summary-target.md", sum_abs }).ok)
    assert_true(rex.exec({ "git", "add", "--", sum_rel }, { cwd = fx.clone_dir }).ok)
    assert_true(rex.exec({ "git", "commit", "-m", "docs: replace summary with symlink" }, { cwd = fx.clone_dir }).ok)
    local sym_sha = git.ref_sha(fx.clone_dir, "refs/heads/" .. fx.branch)

    -- Direct git.show_file_at_ref rejects mode 120000 symlink
    local body, berr = git.show_file_at_ref(fx.clone_dir, sym_sha, sum_rel)
    assert_eq(body, nil, "git.show_file_at_ref MUST reject symlink blob")
    assert_true(tostring(berr):find("symlink", 1, true) ~= nil and tostring(berr):find("120000", 1, true) ~= nil, "error identifies symlink mode 120000")

    fx.st.acceptance = {
      status = "passed",
      ok = true,
      configured = true,
      cmd = "echo ok",
      exit_code = 0,
      timed_out = false,
      branch_sha = acc_sha,
      at = util.now_iso(),
    }
    fx.st.summary_path = sum_cache
    fx.st.stage = "summary"
    assert_true(state.save(fx.rdir, fx.st))

    -- Shared delivery.check rejects symlink summary
    local ok_del, reasons, detail = delivery.check(fx.cfg, fx.rdir, fx.st)
    assert_eq(ok_del, false, "delivery.check rejects symlink 03-summary.md")
    assert_true(detail.codes.summary_missing == true, "codes.summary_missing set")
    assert_true(table.concat(reasons, " "):find("symlink", 1, true) ~= nil, "reason explains symlink rejection")

    -- Manual wf push-back refuses without mutating state.json or origin_repo
    local raw_before = assert(util.read_file(state.state_path(fx.rdir)))
    local ok_pb, _, err_pb = run_main_in_process(fx.iso_repo, { cmd = "push-back", run_dir = fx.rdir, skip_prompt = true })
    assert_eq(ok_pb, false, "manual push-back refuses symlink 03-summary.md")
    assert_true(err_pb:find("symlink", 1, true) ~= nil, "manual push-back error mentions symlink")
    assert_eq(assert(util.read_file(state.state_path(fx.rdir))), raw_before, "F018: state.json unchanged on refusal")
    assert_eq(origin_has_branch(fx.origin, fx.branch), false, "origin untouched by manual push-back")

    -- Daemon auto push-back halts at summary_failed and does NOT push
    stub_daemon_panes()
    local ctx = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
    daemon.reconcile_once(ctx)
    assert_eq(ctx.st.waiting_human, true, "daemon halts on symlink 03-summary.md")
    assert_eq(ctx.st.waiting_kind, "summary_failed", "daemon sets waiting_kind=summary_failed")
    assert_eq(origin_has_branch(fx.origin, fx.branch), false, "origin untouched by daemon")
  end)

  -- 41. T5-R3-08 & T5-R3-01: Single deduplicated acceptance popup when Discuss is unavailable, and offline guard rejects unstubbed rex.exec.start
  test("delivery_gate: acceptance wait fires single deduplicated popup without Discuss and offline guard catches unstubbed rex.exec.start", function()
    local tmp = H.tmpdir("wf-t5-r3-08-dedup")
    local fx = make_fixture(tmp, "r308dd", {
      auto_push_back_on_complete = false,
      auto_prompt_on_complete = true,
      notify_conductor_on_gate = true,
    })
    util.atomic_write(util.join_path(fx.info.cache_root, fx.project, "project.toml"), 'test_cmd = "echo ok"\n')
    stub_daemon_panes()

    -- Verify the offline test guard fails fast if rex.exec.start is invoked without an explicit stub!
    local ok_guard, guard_err = pcall(rex.exec.start, { "rex", "do", "wf_gate_alert" }, { detach = true })
    assert_eq(ok_guard, false, "offline guard rejects unstubbed rex.exec.start")
    assert_true(tostring(guard_err):find("unexpected real rex.exec.start", 1, true) ~= nil, "guard error is explicit")

    -- Now install explicit recording stub before running daemon
    local launched = {}
    H.stub(rex.exec, "start", function(argv)
      launched[#launched + 1] = util.deepcopy(argv)
      return { pid = 93000 + #launched }
    end)

    local ctx = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
    daemon.reconcile_once(ctx)
    finish_active_summary(ctx, "# Clean Acceptance Wait Summary\n")

    assert_eq(ctx.st.waiting_human, true, "parked at acceptance wait")
    assert_eq(ctx.st.waiting_kind, "acceptance", "waiting_kind is acceptance")
    assert_eq(#launched, 1, "EXACTLY 1 popup fired when entering acceptance wait with Discuss unavailable")
    assert_eq(launched[1][3], "wf_acceptance_prompt", "popup is wf_acceptance_prompt (no duplicate wf_gate_alert)")
    assert_true(type(ctx.st.last_fallback_alert_key) == "string" and ctx.st.last_fallback_alert_key:find("nodiscuss:acceptance:", 1, true) ~= nil, "shared fallback alert key persisted")

    -- Restart daemon twice: 0 additional popups
    for boot = 2, 3 do
      local restarted = { cfg = fx.cfg, st = assert(state.load(fx.rdir)), rdir = fx.rdir }
      daemon.reconcile_once(restarted)
      assert_eq(restarted.st.waiting_kind, "acceptance", "boot #" .. boot .. " keeps acceptance wait")
      assert_eq(#launched, 1, "boot #" .. boot .. " fires 0 additional popups")
    end
  end)
end
