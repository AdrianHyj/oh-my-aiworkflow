-- Self-tests for the unified test harness, live-Rex E2E guards,
-- cache_root runtime guards, bin/wf CLI wrapper, and schema-compliant samples.

local util = require("util")
local config = require("config")
local state = require("state")
local dag = require("dag")
local verify = require("verify")
local handoff = require("handoff")
local board = require("board")
local daemon = require("daemon")
local rexc = require("rex_compat")

return function(H)
  local test = H.test
  local assert_eq = H.assert_eq
  local assert_true = H.assert_true
  local assert_error = H.assert_error

  -- 1. tmpdir uniqueness in same second, independent cleanup, instance isolation, and refusal on unmarked/tampered dirs (F3, F6)
  test("harness: tmpdir same-second uniqueness, instance-scoped ownership, and cleanup failure reporting", function()
    local d1, clean1 = H.tmpdir("same-sec")
    local d2 = H.tmpdir("same-sec")
    assert_true(d1 ~= d2, "two tmpdirs created in same second must differ: " .. tostring(d1))
    assert_true(H.has_tmpdir_marker(d1), "d1 has ownership marker")
    assert_true(H.has_tmpdir_marker(d2), "d2 has ownership marker")

    local sentinel2 = util.join_path(d2, "keep-me.txt")
    assert_true(util.write_file(sentinel2, "still-here"), "write sentinel in d2")

    local ok1, err1 = clean1()
    assert_true(ok1, "cleanup d1 succeeded: " .. tostring(err1))
    assert_eq(util.file_exists(util.join_path(d1, H.MARKER_NAME)), false, "d1 removed")
    assert_eq(util.read_file(sentinel2), "still-here", "cleaning d1 must not affect d2")

    -- Create an unmarked subdirectory inside d2 (so cleanup of d2 cleans it after test)
    local unmarked = util.join_path(d2, "plain-unmarked-dir")
    assert_true(util.mkdir_p(unmarked), "mkdir unmarked")
    local u_file = util.join_path(unmarked, "important.txt")
    assert_true(util.write_file(u_file, "do-not-delete"), "write unmarked sentinel")

    local ok_bad, err_bad = H.cleanup_tmpdir(unmarked)
    assert_eq(ok_bad, false, "unmarked dir must be refused")
    assert_true(tostring(err_bad):find("untracked", 1, true) ~= nil, "refusal mentions untracked/ownership")
    assert_eq(util.read_file(u_file), "do-not-delete", "unmarked dir contents untouched")

    -- Copying only the public first line MARKER_MAGIC must still fail has_tmpdir_marker and cleanup_tmpdir
    assert_true(util.write_file(util.join_path(unmarked, H.MARKER_NAME), H.MARKER_MAGIC .. "\n"), "write forged magic-only marker")
    assert_eq(H.has_tmpdir_marker(unmarked), false, "magic-only marker without matching owner_id rejected")
    local ok_bad2, err_bad2 = H.cleanup_tmpdir(unmarked)
    assert_eq(ok_bad2, false, "dir with forged magic-only marker must be refused")
    assert_true(tostring(err_bad2):find("not owned", 1, true) ~= nil, "forged marker refused")
    assert_eq(util.read_file(u_file), "do-not-delete", "unmarked dir still untouched after forged marker")

    -- Two distinct H.new instances MUST refuse to delete each other's tmpdirs (F3)
    local h_a = H.new({ quiet = true })
    local h_b = H.new({ quiet = true })
    local dir_a = h_a.tmpdir("inst-a")
    local dir_b = h_b.tmpdir("inst-b")
    assert_true(h_a.has_tmpdir_marker(dir_a), "h_a owns dir_a")
    assert_eq(h_a.has_tmpdir_marker(dir_b), false, "h_a does NOT own dir_b")
    assert_eq(h_b.has_tmpdir_marker(dir_a), false, "h_b does NOT own dir_a")

    local cross_ab, err_ab = h_a.cleanup_tmpdir(dir_b)
    assert_eq(cross_ab, false, "h_a refused to delete h_b's dir")
    assert_true(tostring(err_ab):find("not owned", 1, true) ~= nil, "cross-instance refusal reason")
    assert_true(util.file_exists(util.join_path(dir_b, H.MARKER_NAME)), "dir_b still exists")

    local cross_ba, err_ba = h_b.cleanup_tmpdir(dir_a)
    assert_eq(cross_ba, false, "h_b refused to delete h_a's dir")
    assert_true(tostring(err_ba):find("not owned", 1, true) ~= nil, "cross-instance refusal reason B->A")
    assert_true(util.file_exists(util.join_path(dir_a, H.MARKER_NAME)), "dir_a still exists")

    -- Tracked dir whose marker was tampered (magic-only or foreign owner_id) or deleted MUST fail cleanup_tmpdir & cleanup_all (F3, F6)
    local orig_marker_a = assert(util.read_file(util.join_path(dir_a, H.MARKER_NAME)))
    assert_true(util.write_file(util.join_path(dir_a, H.MARKER_NAME), H.MARKER_MAGIC .. "\n"), "overwrite with magic-only")
    local ok_forged, err_forged = h_a.cleanup_tmpdir(dir_a)
    assert_eq(ok_forged, false, "tracked dir with magic-only marker refused")
    assert_true(tostring(err_forged):find("ownership marker", 1, true) ~= nil, "forged tracked dir refused on marker")

    assert_true(util.write_file(util.join_path(dir_a, H.MARKER_NAME), H.MARKER_MAGIC .. "\nowner_id=other-owner\n"), "overwrite with foreign owner_id")
    local ok_foreign, err_foreign = h_a.cleanup_tmpdir(dir_a)
    assert_eq(ok_foreign, false, "tracked dir with foreign owner_id refused")
    assert_true(tostring(err_foreign):find("ownership marker", 1, true) ~= nil, "foreign owner_id refused")

    os.remove(util.join_path(dir_a, H.MARKER_NAME))
    local all_ok_missing, all_errs_missing = h_a.cleanup_all()
    assert_eq(all_ok_missing, false, "cleanup_all MUST fail when existing tracked dir lost its marker")
    assert_true(table.concat(all_errs_missing, "; "):find("ownership marker", 1, true) ~= nil, "cleanup_all error mentions ownership marker")
    local still_exists = rex.exec({ "test", "-d", dir_a })
    assert_true(still_exists and still_exists.ok, "dir_a was NOT deleted when marker was missing")

    -- Restore valid marker so h_a can clean dir_a, and also verify already-deleted dir does not fail cleanup_all
    assert_true(util.write_file(util.join_path(dir_a, H.MARKER_NAME), orig_marker_a), "restore marker")
    local dir_gone = h_a.tmpdir("already-gone")
    local ok_rm_gone = h_a.cleanup_tmpdir(dir_gone)
    assert_true(ok_rm_gone, "pre-cleaned dir_gone")
    local dir_external_gone = h_a.tmpdir("externally-gone")
    rex.exec({ "rm", "-rf", dir_external_gone })
    local all_ok_a, all_errs_a = h_a.cleanup_all()
    assert_eq(all_ok_a, true, "cleanup_all succeeds for valid dir and already-absent dir: " .. table.concat(all_errs_a, "; "))
    local all_ok_b, all_errs_b = h_b.cleanup_all()
    assert_eq(all_ok_b, true, "h_b cleanup_all succeeds: " .. table.concat(all_errs_b, "; "))

    local ok2, err2 = H.cleanup_tmpdir(d2)
    assert_true(ok2, "cleanup d2 succeeded: " .. tostring(err2))
  end)

  -- 2. Unit loader failure handling (including missing/unreadable dir F9), only= filter, assert_error, and stub auto-restore
  test("harness: load_unit_dir counts load and dir errors, only= filters tests, stub auto-restores", function()
    local udir = H.tmpdir("unit-loader-test")
    assert_true(util.write_file(util.join_path(udir, "01_good.lua"), [[
return function(h)
  h.test("loaded_good_case", function()
    h.assert_eq(2 + 2, 4)
  end)
end
]]), "write good unit file")
    assert_true(util.write_file(util.join_path(udir, "02_syntax_err.lua"), "function broken( !!!\n"), "write syntax error file")
    assert_true(util.write_file(util.join_path(udir, "03_non_func.lua"), "return { not_a_function = true }\n"), "write non-function file")
    assert_true(util.write_file(util.join_path(udir, "04_runtime_err.lua"), "error('boom on load')\n"), "write runtime error file")

    local sub = H.new({ quiet = true })
    local all_ok = sub.load_unit_dir(udir)
    local sum = sub.summary()
    assert_eq(all_ok, false, "load_unit_dir returns false when any file fails")
    assert_eq(sum.passed, 1, "good unit file ran")
    assert_eq(sum.failed, 3, "syntax, non-function, and runtime errors all counted as failures")

    -- Missing directory must fail and call record_failure (F9)
    local sub_missing = H.new({ quiet = true })
    local ok_missing = sub_missing.load_unit_dir(util.join_path(udir, "does-not-exist"))
    local sum_missing = sub_missing.summary()
    assert_eq(ok_missing, false, "missing unit dir returns false")
    assert_eq(sum_missing.failed, 1, "missing unit dir recorded as failure")
    assert_true(table.concat(sum_missing.errors, "; "):find("does not exist", 1, true) ~= nil, "missing dir error explained")

    -- Unreadable / find-failing directory must also fail and record_failure (F9, R4-F4)
    local sub_unreadable = H.new({ quiet = true })
    local empty_dir = util.join_path(udir, "unreadable-dir")
    assert_true(util.mkdir_p(empty_dir), "mkdir unreadable-dir")
    local orig_exec = rex.exec
    local restore_exec = H.stub(rex, "exec", setmetatable({ start = orig_exec.start }, {
      __call = function(_, argv, opts)
        if type(argv) == "table" and argv[1] == "find" and argv[2] == empty_dir then
          return { ok = false, code = 1, stdout = "", stderr = "Permission denied" }
        end
        return orig_exec(argv, opts)
      end,
    }))
    local ok_unread = sub_unreadable.load_unit_dir(empty_dir)
    restore_exec()
    local sum_unread = sub_unreadable.summary()
    assert_eq(ok_unread, false, "unreadable unit dir returns false")
    assert_eq(sum_unread.failed, 1, "unreadable unit dir recorded as failure")
    assert_true(table.concat(sum_unread.errors, "; "):find("Permission denied", 1, true) ~= nil, "find error propagated")

    -- R4-F4: Leading-space filename (" a.lua") coexisting with "a.lua" MUST NOT be trimmed/collapsed
    local spaced_dir = util.join_path(udir, "spaced-unit-dir")
    assert_true(util.mkdir_p(spaced_dir), "mkdir spaced-unit-dir")
    local plain_a = util.join_path(spaced_dir, "a.lua")
    local leading_space_a = spaced_dir .. "/ a.lua"
    assert_true(util.write_file(plain_a, [[
return function(h)
  h.test("plain_a_case", function()
    h.assert_eq(1, 1)
  end)
end
]]), "write plain a.lua")
    assert_true(util.write_file(leading_space_a, "error('leading-space-unit-boom')\n"), "write leading-space ' a.lua'")
    local syn_ok, syn_count, syn_fails = H.check_syntax({ spaced_dir })
    assert_eq(syn_ok, true, "check_syntax passes both a.lua and ' a.lua': " .. table.concat(syn_fails, "; "))
    assert_eq(syn_count, 2, "check_syntax discovered both files via NUL-delimited find")
    local sub_spaced = H.new({ quiet = true })
    local ok_spaced, loaded_spaced = sub_spaced.load_unit_dir(spaced_dir)
    local sum_spaced = sub_spaced.summary()
    assert_eq(ok_spaced, false, "load_unit_dir fails when ' a.lua' errors on load (R4-F4)")
    assert_eq(#loaded_spaced, 2, "load_unit_dir loaded both a.lua and ' a.lua' separately")
    assert_eq(sum_spaced.passed, 1, "plain a.lua test passed")
    assert_eq(sum_spaced.failed, 1, "leading-space ' a.lua' failure counted (not silently skipped)")
    assert_true(table.concat(sum_spaced.errors, "; "):find("leading-space-unit-boom", 1, true) ~= nil, "exact error from ' a.lua' recorded")

    -- Readable empty directory succeeds with 0 failures
    local sub_empty = H.new({ quiet = true })
    local ok_empty, loaded_empty = sub_empty.load_unit_dir(empty_dir)
    assert_eq(ok_empty, true, "readable empty unit dir returns true")
    assert_eq(#loaded_empty, 0, "no files loaded from empty dir")
    assert_eq(sub_empty.summary().failed, 0, "no failures for readable empty dir")

    -- Test only=<keyword> filter
    local filtered = H.new({ quiet = true, only = "alpha" })
    local ran = {}
    filtered.test("alpha case", function() ran[#ran + 1] = "alpha" end)
    filtered.test("beta case", function() ran[#ran + 1] = "beta" end)
    local fsum = filtered.summary()
    assert_eq(#ran, 1, "only matching test executed")
    assert_eq(ran[1], "alpha", "matching test name")
    assert_eq(fsum.passed, 1, "1 passed")
    assert_eq(fsum.skipped, 1, "1 skipped")
    assert_eq(fsum.failed, 0, "0 failed")

    -- Test stub auto-restore on both pass and error
    local target = { fn = function() return "orig" end }
    local sub2 = H.new({ quiet = true })
    sub2.test("stub restores on pass", function()
      sub2.stub(target, "fn", function() return "stubbed" end)
      sub2.assert_eq(target.fn(), "stubbed")
    end)
    assert_eq(target.fn(), "orig", "stub restored after passing test")

    sub2.test("stub restores on error", function()
      sub2.stub(target, "fn", function() return "stubbed-err" end)
      error("intentional failure")
    end)
    assert_eq(target.fn(), "orig", "stub restored after failing test")

    -- Test assert_error
    local msg = assert_error(function() error("expected-token-42") end, "expected-token-42")
    assert_true(msg:find("expected-token-42", 1, true) ~= nil, "assert_error returns error text")
    assert_error(function()
      assert_error(function() return "no error" end)
    end, "expected error")

    H.cleanup_tmpdir(udir)
  end)

  -- 3. Live Rex E2E guard: fails before ANY side effect when WF_ALLOW_LIVE_REX is truly nil / unset / non-"1" (F7, F5, F4 static checks)
  test("isolation: run_e2e.lua and run_gates_e2e.lua fail before side effects without WF_ALLOW_LIVE_REX=1", function()
    local e2e_files = {
      util.join_path(H.REPO_ROOT, "tests", "run_e2e.lua"),
      util.join_path(H.REPO_ROOT, "tests", "run_gates_e2e.lua"),
    }

    local cases = {
      { label = "unset(nil)", is_nil = true, val = nil },
      { label = "empty", is_nil = false, val = "" },
      { label = "zero", is_nil = false, val = "0" },
      { label = "true", is_nil = false, val = "true" },
    }

    for _, fpath in ipairs(e2e_files) do
      local fname = util.basename(fpath)
      local chunk, lerr = loadfile(fpath)
      assert_true(chunk ~= nil, fname .. " must compile cleanly: " .. tostring(lerr))

      for _, c in ipairs(cases) do
        local side_effects = {}
        local stderr_buf = {}
        local env_checks = {}
        local tripwire_rex = setmetatable({}, {
          __index = function(_, k)
            side_effects[#side_effects + 1] = "rex." .. tostring(k)
            error("SIDE_EFFECT: accessed rex." .. tostring(k))
          end,
        })
        local fake_env = {
          os = {
            getenv = function(k)
              if k == "WF_ALLOW_LIVE_REX" then
                if c.is_nil then
                  env_checks[#env_checks + 1] = "nil"
                  return nil
                else
                  env_checks[#env_checks + 1] = c.val
                  return c.val
                end
              end
              side_effects[#side_effects + 1] = "os.getenv(" .. tostring(k) .. ")"
              return nil
            end,
            execute = function()
              side_effects[#side_effects + 1] = "os.execute"
              error("SIDE_EFFECT: os.execute")
            end,
          },
          io = {
            stderr = {
              write = function(_, s)
                stderr_buf[#stderr_buf + 1] = tostring(s)
              end,
            },
            open = function(p)
              side_effects[#side_effects + 1] = "io.open(" .. tostring(p) .. ")"
              error("SIDE_EFFECT: io.open")
            end,
          },
          rex = tripwire_rex,
          require = function(m)
            side_effects[#side_effects + 1] = "require(" .. tostring(m) .. ")"
            error("SIDE_EFFECT: require")
          end,
          dofile = function(p)
            side_effects[#side_effects + 1] = "dofile(" .. tostring(p) .. ")"
            error("SIDE_EFFECT: dofile")
          end,
          debug = {
            getinfo = function()
              side_effects[#side_effects + 1] = "debug.getinfo"
              error("SIDE_EFFECT: debug.getinfo")
            end,
          },
          error = error,
          tostring = tostring,
          print = print,
        }
        setfenv(chunk, fake_env)
        local ok, err = pcall(chunk)
        assert_eq(ok, false, fname .. " must fail when WF_ALLOW_LIVE_REX=" .. c.label)
        assert_eq(#env_checks, 1, fname .. " checked WF_ALLOW_LIVE_REX once for " .. c.label)
        if c.is_nil then
          assert_eq(env_checks[1], "nil", fname .. " actually received nil for unset case")
        end
        assert_eq(#side_effects, 0, fname .. " had side effects before guard: " .. table.concat(side_effects, ", "))
        assert_true(tostring(err):find("WF_ALLOW_LIVE_REX", 1, true) ~= nil, fname .. " error mentions WF_ALLOW_LIVE_REX")
        local stderr_text = table.concat(stderr_buf)
        assert_true(stderr_text:find("WF_ALLOW_LIVE_REX", 1, true) ~= nil, fname .. " stderr explains WF_ALLOW_LIVE_REX")
      end
    end

    -- Static audit: no hardcoded .gemini scratch paths, no raw session.destroy, proper protected session order & test O flags
    for _, rel in ipairs({ "tests/run_tests.lua", "tests/run_e2e.lua", "tests/run_gates_e2e.lua" }) do
      local body = assert(util.read_file(util.join_path(H.REPO_ROOT, rel)))
      assert_eq(body:find("/%.gemini/", 1) ~= nil, false, rel .. " must not hardcode .gemini scratch paths")
      assert_eq(body:find('session%.destroy', 1) ~= nil, false, rel .. " must use H.cleanup_sessions / rexc.destroy_session")
    end

    local e2e_body = assert(util.read_file(util.join_path(H.REPO_ROOT, "tests", "run_e2e.lua")))
    local p_pcall = e2e_body:find("pcall%(function%(%)", 1)
    local p_create = e2e_body:find("rexc%.create_session", 1)
    local p_track = e2e_body:find("H%.track_session", 1)
    local p_attach = e2e_body:find("rexc%.ensure_attached", 1)
    assert_true(p_pcall and p_create and p_track and p_attach, "run_e2e.lua has protected session lifecycle calls")
    assert_true(p_pcall < p_create and p_create < p_track and p_track < p_attach,
      "run_e2e.lua creates, tracks, and attaches session inside pcall in safe order (F5)")
    assert_true(e2e_body:find("H%.cleanup_tmpdirs_if_safe", 1) ~= nil,
      "run_e2e.lua guards tmpdir cleanup with H.cleanup_tmpdirs_if_safe (R3-F6)")
    assert_true(e2e_body:find("sessions_ok%s*=%s*clean_sess_ok", 1) ~= nil,
      "run_e2e.lua passes sessions_ok=clean_sess_ok to H.cleanup_tmpdirs_if_safe (R5-F2)")

    local gates_body = assert(util.read_file(util.join_path(H.REPO_ROOT, "tests", "run_gates_e2e.lua")))
    assert_eq(gates_body:find("board%.ensure_open%(cfg,", 1) ~= nil, false, "run_gates_e2e.lua test O must pass loaded_cfg_o (not cfg) to board.ensure_open (R4-F3)")
    assert_eq(gates_body:find("board%.ensure_open%(cfg,%s*REPO_ROOT", 1) ~= nil, false, "run_gates_e2e.lua must not pass REPO_ROOT to board.ensure_open")
    assert_true(gates_body:find("local%s+cfg_close%s*=%s*util%.deepcopy%(loaded_cfg_o%)", 1) ~= nil,
      "test O constructs cfg_close from loaded_cfg_o so _repo_root stays isolated (R4-F3)")
    assert_true(gates_body:find("cfg_close%.settings%.auto_close_finished_workers%s*=%s*true", 1) ~= nil,
      "test O explicitly enables auto_close_finished_workers on cfg_close (F4)")
    assert_true(gates_body:find("cfg_close%.settings%.force_close_workers%s*=%s*true", 1) ~= nil,
      "test O retains force_close_workers on cfg_close (F4)")
    assert_true(gates_body:find("H%.verify_owned_session%(disc_active%.session_id", 1) ~= nil,
      "test I verifies ownership before discard close_session=true (F2)")
    assert_true(gates_body:find("H%.run_with_session_guard", 1) ~= nil,
      "run_gates_e2e.lua wraps session-creating subprocess calls with H.run_with_session_guard (R5-F1)")
    assert_true(gates_body:find("board_auto_start_daemon", 1) ~= nil,
      "test O verifies board_auto_start_daemon is disabled to eliminate approve-plan watchdog race (R3-F3)")
    assert_true(gates_body:find("assert_true%(ok_track_h", 1) ~= nil and gates_body:find("assert_true%(ok_track_m", 1) ~= nil,
      "run_gates_e2e.lua tests H and M assert H.track_pid return values (R4-F2)")
    assert_true(gates_body:find("H%.probe_pid_alive%(started_daemon_pid%)%s*==%s*\"exited\"", 1) ~= nil,
      "test M uses three-state H.probe_pid_alive == 'exited' before marking exited/untracking (R4-F2)")
    assert_true(gates_body:find("H%.track_pid%(tracked_pids", 1) ~= nil and gates_body:find("H%.untrack_pid%(tracked_pids", 1) ~= nil and gates_body:find("H%.stop_tracked_pids%(tracked_pids%)", 1) ~= nil,
      "run_gates_e2e.lua tracks, untracks on exit, and stops background daemon PIDs (R3-F2)")
    assert_true(gates_body:find("started%.daemon%.started%s*==%s*true", 1) ~= nil,
      "test M only tracks daemon PID when started == true (R3-F2)")
    assert_true(gates_body:find("H%.cleanup_tmpdirs_if_safe", 1) ~= nil,
      "run_gates_e2e.lua guards tmpdir cleanup with H.cleanup_tmpdirs_if_safe (R3-F6)")
    assert_true(gates_body:find("sessions_ok%s*=%s*all_sess_ok", 1) ~= nil,
      "run_gates_e2e.lua passes sessions_ok=all_sess_ok to H.cleanup_tmpdirs_if_safe (R5-F2)")
  end)

  -- 4. make_cfg (default + fake_target_script R2-F4) and make_repo_cfg (comments/quotes + strict verification R2-F2) + Test O auto-close sweep (F4)
  test("harness: make_cfg isolates all profile bins, work_root, cache_root, and disables side-effect flags", function()
    local function assert_cfg_isolated(cfg, info, label)
      local real_base = handoff.resolve_real_path(info.base_dir)
      local real_work = handoff.resolve_real_path(cfg.settings.work_root)
      local real_cache = handoff.resolve_real_path(cfg.settings.cache_root)

      assert_true(util.starts_with(real_work, real_base .. "/"), label .. ": work_root inside tmpdir: " .. tostring(real_work))
      assert_true(util.starts_with(real_cache, real_base .. "/"), label .. ": cache_root inside tmpdir: " .. tostring(real_cache))

      -- Side-effect flags disabled by default
      assert_eq(cfg.settings.auto_open_board, false, label .. ": auto_open_board default false")
      assert_eq(cfg.settings.auto_prompt_on_complete, false, label .. ": auto_prompt_on_complete default false")
      assert_eq(cfg.settings.notify_conductor_on_gate, false, label .. ": notify_conductor_on_gate default false")
      assert_eq(cfg.settings.board_desktop_notifications, false, label .. ": board_desktop_notifications default false")
      assert_eq(cfg.settings.board_auto_start_daemon, false, label .. ": board_auto_start_daemon default false")
      assert_eq(cfg.settings.auto_push_back_on_complete, false, label .. ": auto_push_back_on_complete default false")
      assert_eq(cfg.settings.auto_close_finished_workers, false, label .. ": auto_close_finished_workers default false")
      assert_eq(cfg.settings.check_agy_usage, false, label .. ": check_agy_usage default false")
      assert_eq(cfg.settings.auto_fallback_on_quota, false, label .. ": auto_fallback_on_quota default false")
      assert_eq(cfg.settings.auto_fallback_conductor_quota, false, label .. ": auto_fallback_conductor_quota default false")

      -- Every profile bin resolves physically inside tmpdir and is executable
      local profile_count = 0
      for pname, p in pairs(cfg.profiles) do
        profile_count = profile_count + 1
        assert_true(type(p.bin) == "string" and p.bin ~= "", label .. ": " .. pname .. " has bin")
        local real_bin = handoff.resolve_real_path(p.bin)
        assert_true(util.starts_with(real_bin, real_base .. "/"), label .. ": " .. pname .. " real bin inside tmpdir: " .. tostring(real_bin))
        local xr = rex.exec({ "test", "-x", p.bin })
        assert_true(xr and xr.ok, label .. ": " .. pname .. " fake bin is executable")
      end
      assert_true(profile_count >= 4, label .. ": checked all model profiles")
      return real_base
    end

    local cfg, info = H.make_cfg()
    assert_cfg_isolated(cfg, info, "default make_cfg")

    -- R2-F4: fake_target_script branch (used by run_e2e.lua) must copy into tmpdir instead of linking/chmodding worktree file
    local fake_src = util.join_path(H.REPO_ROOT, "tests", "fake_agent.sh")
    local real_fake_src = handoff.resolve_real_path(fake_src)
    local cfg_target, info_target = H.make_cfg(nil, { fake_target_script = fake_src })
    assert_cfg_isolated(cfg_target, info_target, "fake_target_script make_cfg")
    for pname, p in pairs(cfg_target.profiles) do
      local real_bin = handoff.resolve_real_path(p.bin)
      assert_true(real_bin ~= real_fake_src, "fake_target_script " .. pname .. " must resolve to temp copy, not worktree script")
    end
    H.cleanup_tmpdir(info_target.base_dir)

    -- Materialized repo config preserves every isolation invariant after TOML round-trip
    local repo_dir, loaded = H.make_repo_cfg(util.join_path(info.base_dir, "iso-repo"), cfg)
    assert_eq(loaded.settings.work_root, cfg.settings.work_root, "TOML work_root preserved")
    assert_eq(loaded.settings.cache_root, cfg.settings.cache_root, "TOML cache_root preserved")
    assert_eq(loaded.settings.auto_open_board, false, "TOML auto_open_board false")
    assert_eq(loaded.settings.auto_prompt_on_complete, false, "TOML auto_prompt_on_complete false")
    assert_eq(loaded.settings.notify_conductor_on_gate, false, "TOML notify_conductor_on_gate false")
    assert_eq(loaded.settings.board_desktop_notifications, false, "TOML board_desktop_notifications false")
    assert_eq(loaded.settings.board_auto_start_daemon, false, "TOML board_auto_start_daemon false")
    assert_eq(loaded.settings.auto_push_back_on_complete, false, "TOML auto_push_back_on_complete false")
    assert_eq(loaded.settings.auto_close_finished_workers, false, "TOML auto_close_finished_workers false")
    for pname, p in pairs(loaded.profiles) do
      assert_eq(p.bin, cfg.profiles[pname].bin, "TOML profile " .. pname .. " bin pinned")
    end
    assert_true(util.file_exists(util.join_path(repo_dir, "config", "models.toml")), "models.toml written")

    -- R2-F2: Source TOML with inline section comments and quoted section names must still be 100% isolated
    local commented_src = util.join_path(info.base_dir, "commented-src-repo")
    util.mkdir_p(util.join_path(commented_src, "config"))
    assert_true(util.write_file(util.join_path(commented_src, "config", "models.toml"), table.concat({
      '[settings] # defaults with inline comment',
      'work_root = "~/real-aiw" # must be overridden',
      'cache_root = "~/.real-aiworkflow" # must be overridden',
      'auto_open_board = true # must become false',
      'auto_prompt_on_complete = true',
      'auto_push_back_on_complete = true',
      'notify_conductor_on_gate = true',
      'board_desktop_notifications = true',
      'lockfile_patterns = [',
      '  "package-lock.json", # inline array comment',
      ']',
      '',
      '[profiles."custom_claude"] # quoted profile section + inline comment',
      'tool = "claude"',
      'model = "claude-opus-5-6"',
      'bin = "/usr/local/bin/real-claude" # must be replaced with fake bin',
      '',
      '[profiles."custom_codex"] # another quoted profile',
      'tool = "codex"',
      'model = "gpt-6.2-sol"',
      '',
      '[profiles.plain_agy] # unquoted profile + inline comment',
      'tool = "agy"',
      'model = "gemini-4-neon-high"',
      '',
      '[profiles."spaced prof"] # quoted section with space',
      'tool = "claude"',
      'model = "sonnet"',
      '',
      '[roles.discuss] # role with comment',
      'profile = "custom_claude"',
      'fallback = ["custom_codex", "plain_agy"]',
    }, "\n") .. "\n"), "write commented models.toml")

    local cfg_c, info_c = H.make_cfg(nil, { source_repo_root = commented_src })
    local real_base_c = assert_cfg_isolated(cfg_c, info_c, "commented/quoted TOML make_cfg")
    local _, loaded_c = H.make_repo_cfg(util.join_path(info_c.base_dir, "iso-commented"), cfg_c)
    assert_eq(loaded_c.settings.work_root, cfg_c.settings.work_root, "commented [settings] work_root isolated")
    assert_eq(loaded_c.settings.cache_root, cfg_c.settings.cache_root, "commented [settings] cache_root isolated")
    assert_eq(loaded_c.settings.auto_open_board, false, "commented [settings] auto_open_board disabled")
    assert_eq(loaded_c.settings.board_desktop_notifications, false, "commented [settings] board_desktop_notifications disabled")
    for _, pname in ipairs({ "custom_claude", "custom_codex", "plain_agy", "spaced prof" }) do
      assert_true(loaded_c.profiles[pname] ~= nil, "reloaded commented TOML kept profile " .. pname)
      local rb = handoff.resolve_real_path(loaded_c.profiles[pname].bin)
      assert_true(util.starts_with(rb, real_base_c .. "/"), "reloaded profile " .. pname .. " bin strictly isolated: " .. tostring(rb))
    end

    -- R2-F2: make_repo_cfg MUST reject an unisolated profile bin or cache_root escaping _isolated_base_dir
    local bad_bin_cfg = util.deepcopy(cfg_c)
    bad_bin_cfg.profiles.custom_claude.bin = "/bin/sh"
    assert_error(function()
      H.make_repo_cfg(util.join_path(info_c.base_dir, "bad-bin-repo"), bad_bin_cfg)
    end, "escaped base_dir", "make_repo_cfg rejects profile bin outside isolated base_dir")

    local bad_cache_cfg = util.deepcopy(cfg_c)
    bad_cache_cfg.settings.cache_root = "/tmp/outside-cache"
    assert_error(function()
      H.make_repo_cfg(util.join_path(info_c.base_dir, "bad-cache-repo"), bad_cache_cfg)
    end, "escaped base_dir", "make_repo_cfg rejects cache_root outside isolated base_dir")

    -- R3-F4: Direct H.make_cfg MUST reject out-of-bounds work_root/cache_root/fake_bin_dir,
    -- out-of-bounds overrides, escaping symlinks, missing/non-executable fake bins, and external profile bin symlinks
    -- BEFORE creating any outside directory or writing files.
    local f4_outer = H.tmpdir("make-cfg-f4-outer")
    local f4_base = util.join_path(f4_outer, "base")
    local f4_outside = util.join_path(f4_outer, "outside")
    util.mkdir_p(f4_base)
    util.mkdir_p(f4_outside)

    local bad_work_dir = util.join_path(f4_outside, "should-not-create-work")
    assert_error(function()
      H.make_cfg(f4_base, { work_root = bad_work_dir })
    end, "escaped base_dir", "make_cfg rejects out-of-bounds work_root")
    assert_eq((rex.exec({ "test", "-e", bad_work_dir })).ok, false, "out-of-bounds work_root was NOT created")

    local bad_cache_dir = util.join_path(f4_outside, "should-not-create-cache")
    assert_error(function()
      H.make_cfg(f4_base, { cache_root = bad_cache_dir })
    end, "escaped base_dir", "make_cfg rejects out-of-bounds cache_root")
    assert_eq((rex.exec({ "test", "-e", bad_cache_dir })).ok, false, "out-of-bounds cache_root was NOT created")

    local bad_fbin_dir = util.join_path(f4_outside, "should-not-create-fbin")
    assert_error(function()
      H.make_cfg(f4_base, { fake_bin_dir = bad_fbin_dir })
    end, "escaped base_dir", "make_cfg rejects out-of-bounds fake_bin_dir")
    assert_eq((rex.exec({ "test", "-e", bad_fbin_dir })).ok, false, "out-of-bounds fake_bin_dir was NOT created")

    local bad_ov_work = util.join_path(f4_outside, "override-work")
    assert_error(function()
      H.make_cfg(f4_base, { overrides = { work_root = bad_ov_work } })
    end, "escaped base_dir", "make_cfg rejects out-of-bounds overrides.work_root")
    assert_eq((rex.exec({ "test", "-e", bad_ov_work })).ok, false, "overrides.work_root was NOT created")

    local bad_ov_cache = util.join_path(f4_outside, "override-cache")
    assert_error(function()
      H.make_cfg(f4_base, { settings = { cache_root = bad_ov_cache } })
    end, "escaped base_dir", "make_cfg rejects out-of-bounds settings.cache_root")
    assert_eq((rex.exec({ "test", "-e", bad_ov_cache })).ok, false, "settings.cache_root was NOT created")

    -- Escaping symlink inside base_dir pointing to f4_outside
    local escape_link = util.join_path(f4_base, "escape-link")
    assert_true(rex.exec({ "ln", "-s", f4_outside, escape_link }).ok, "create escape_link")
    local symlink_work = util.join_path(escape_link, "sym-work")
    assert_error(function()
      H.make_cfg(f4_base, { work_root = symlink_work })
    end, "escaped base_dir", "make_cfg rejects symlink-escaped work_root")
    assert_eq((rex.exec({ "test", "-e", util.join_path(f4_outside, "sym-work") })).ok, false, "symlink-escaped dir was NOT created")

    -- Empty custom fake_bin_dir (missing fake tool binaries) MUST be rejected
    local empty_fbin = util.join_path(f4_base, "empty-fbin")
    util.mkdir_p(empty_fbin)
    assert_error(function()
      H.make_cfg(f4_base, { fake_bin_dir = empty_fbin })
    end, "missing or not executable", "make_cfg rejects empty fake_bin_dir")

    -- Non-executable tool binary in custom fake_bin_dir MUST be rejected
    local noexec_fbin = util.join_path(f4_base, "noexec-fbin")
    H.make_fake_bin(noexec_fbin)
    assert_true(rex.exec({ "chmod", "-x", util.join_path(noexec_fbin, "agent.sh") }).ok, "chmod -x agent.sh")
    assert_error(function()
      H.make_cfg(f4_base, { fake_bin_dir = noexec_fbin })
    end, "missing or not executable", "make_cfg rejects non-executable profile bin")

    -- Profile bin symlink pointing outside base_dir (e.g., /bin/sh) MUST be rejected
    local ext_fbin = util.join_path(f4_base, "ext-link-fbin")
    H.make_fake_bin(ext_fbin)
    assert_true(rex.exec({ "rm", "-f", util.join_path(ext_fbin, "claude") }).ok, "rm fake claude")
    assert_true(rex.exec({ "ln", "-s", "/bin/sh", util.join_path(ext_fbin, "claude") }).ok, "link claude -> /bin/sh")
    assert_error(function()
      H.make_cfg(f4_base, { fake_bin_dir = ext_fbin })
    end, "escaped base_dir", "make_cfg rejects profile bin symlink pointing outside base_dir")

    -- R3-F5: Calling H.make_repo_cfg twice on the SAME dir MUST NOT follow dir symlinks into REPO_ROOT
    local repeat_dir = util.join_path(f4_base, "repeat-repo-cfg")
    local cfg_r1 = H.make_cfg(f4_base, { tag = "r1", overrides = { max_rounds = 4 } })
    local cfg_r2 = H.make_cfg(f4_base, { tag = "r2", overrides = { max_rounds = 7 } })
    local _, loaded_r1 = H.make_repo_cfg(repeat_dir, cfg_r1)
    assert_eq(loaded_r1.settings.max_rounds, 4, "first make_repo_cfg wrote max_rounds=4")
    local _, loaded_r2 = H.make_repo_cfg(repeat_dir, cfg_r2)
    assert_eq(loaded_r2.settings.max_rounds, 7, "second make_repo_cfg on same dir updated max_rounds=7")
    for _, sub in ipairs({ "bin", "lua", "roles", "schemas" }) do
      local nested = util.join_path(H.REPO_ROOT, sub, sub)
      local chk = rex.exec({ "sh", "-c", '[ -e "$1" ] || [ -L "$1" ]', "wf-nested-check", nested })
      assert_eq(chk and chk.ok, false, "REPO_ROOT must NOT contain nested symlink " .. nested .. " (R3-F5)")
    end

    -- Replacing a mismatched symlink replaces it safely without writing into the old target dir
    local other_target = util.join_path(f4_base, "other-target-dir")
    util.mkdir_p(other_target)
    local mismatched_dir = util.join_path(f4_base, "mismatched-repo-cfg")
    util.mkdir_p(mismatched_dir)
    assert_true(rex.exec({ "ln", "-s", other_target, util.join_path(mismatched_dir, "bin") }).ok, "create mismatched bin symlink")
    H.make_repo_cfg(mismatched_dir, cfg_r1)
    local chk_old = rex.exec({ "sh", "-c", '[ -e "$1" ] || [ -L "$1" ]', "wf-old-check", util.join_path(other_target, "bin") })
    assert_eq(chk_old and chk_old.ok, false, "mismatched symlink replacement did NOT write into old target dir")

    -- Non-symlink real directory at <dir>/bin MUST be refused instead of overwritten or nested
    local realdir_repo = util.join_path(f4_base, "realdir-repo-cfg")
    util.mkdir_p(util.join_path(realdir_repo, "bin"))
    assert_error(function()
      H.make_repo_cfg(realdir_repo, cfg_r1)
    end, "non-symlink", "make_repo_cfg refuses existing real directory at symlink target")

    -- R4-F1: Pre-existing external symlinks at agent.sh, tripwire.sh, copied script, config/,
    -- config/models.toml, and out-of-bounds / REPO_ROOT-subpath make_repo_cfg output dirs MUST
    -- be refused BEFORE writing or chmod, leaving external sentinel contents AND permissions intact!
    local function get_file_mode(path)
      local r = rex.exec({ "sh", "-c", 'stat -f "%Mp%Lp" "$1" 2>/dev/null || stat -c "%a" "$1"', "wf-stat-mode", path })
      assert_true(r and r.ok, "stat mode failed for " .. tostring(path))
      return util.trim(r.stdout)
    end

    local ext_sentinel_dir = util.join_path(f4_outside, "f1-sentinels")
    util.mkdir_p(ext_sentinel_dir)
    local function make_sentinel(name, body)
      local p = util.join_path(ext_sentinel_dir, name)
      assert_true(util.write_file(p, body), "write sentinel " .. name)
      assert_true(rex.exec({ "chmod", "0644", p }).ok, "chmod 0644 sentinel " .. name)
      return p, get_file_mode(p)
    end

    -- Case F1.1: agent.sh symlink pointing outside
    local s_agent, m_agent = make_sentinel("ext-agent.txt", "SENTINEL-AGENT-UNTOUCHED\n")
    local sym_agent_bin = util.join_path(f4_base, "sym-agent-fbin")
    util.mkdir_p(sym_agent_bin)
    assert_true(rex.exec({ "ln", "-s", s_agent, util.join_path(sym_agent_bin, "agent.sh") }).ok, "link agent.sh -> external sentinel")
    assert_error(function()
      H.make_fake_bin(sym_agent_bin, "#!/bin/sh\necho OVERWRITTEN\n", { base_dir = f4_base })
    end, "symlink", "make_fake_bin refuses external agent.sh symlink (R4-F1)")
    assert_eq(util.read_file(s_agent), "SENTINEL-AGENT-UNTOUCHED\n", "external agent sentinel content untouched")
    assert_eq(get_file_mode(s_agent), m_agent, "external agent sentinel permissions untouched")
    assert_eq((rex.exec({ "test", "-x", s_agent })).ok, false, "external agent sentinel was NOT chmod +x")

    -- Case F1.2: tripwire.sh symlink pointing outside
    local s_trip, m_trip = make_sentinel("ext-tripwire.txt", "SENTINEL-TRIPWIRE-UNTOUCHED\n")
    local sym_trip_bin = util.join_path(f4_base, "sym-trip-fbin")
    util.mkdir_p(sym_trip_bin)
    assert_true(rex.exec({ "ln", "-s", s_trip, util.join_path(sym_trip_bin, "tripwire.sh") }).ok, "link tripwire.sh -> external sentinel")
    assert_error(function()
      H.make_tripwire_bin(sym_trip_bin, util.join_path(f4_base, "tw.log"), { base_dir = f4_base })
    end, "symlink", "make_tripwire_bin refuses external tripwire.sh symlink (R4-F1)")
    assert_eq(util.read_file(s_trip), "SENTINEL-TRIPWIRE-UNTOUCHED\n", "external tripwire sentinel content untouched")
    assert_eq(get_file_mode(s_trip), m_trip, "external tripwire sentinel permissions untouched")
    assert_eq((rex.exec({ "test", "-x", s_trip })).ok, false, "external tripwire sentinel was NOT chmod +x")

    -- Case F1.3: copied target script (fake_agent.sh) symlink pointing outside
    local s_copy, m_copy = make_sentinel("ext-copy.txt", "SENTINEL-COPY-UNTOUCHED\n")
    local sym_copy_bin = util.join_path(f4_base, "sym-copy-fbin")
    util.mkdir_p(sym_copy_bin)
    assert_true(rex.exec({ "ln", "-s", s_copy, util.join_path(sym_copy_bin, "fake_agent.sh") }).ok, "link fake_agent.sh -> external sentinel")
    assert_error(function()
      H.link_fake_bin(sym_copy_bin, fake_src, { base_dir = f4_base })
    end, "symlink", "link_fake_bin refuses external copied target script symlink (R4-F1)")
    assert_eq(util.read_file(s_copy), "SENTINEL-COPY-UNTOUCHED\n", "external copy sentinel content untouched")
    assert_eq(get_file_mode(s_copy), m_copy, "external copy sentinel permissions untouched")
    assert_eq((rex.exec({ "test", "-x", s_copy })).ok, false, "external copy sentinel was NOT chmod +x")

    -- Case F1.4: <dir>/config symlink pointing to external config dir
    local ext_cfg_dir = util.join_path(ext_sentinel_dir, "ext-config")
    util.mkdir_p(ext_cfg_dir)
    local s_cfg_toml, m_cfg_toml = make_sentinel("ext-config/models.toml", "# EXT CONFIG SENTINEL\n")
    local sym_cfg_repo = util.join_path(f4_base, "sym-config-repo")
    util.mkdir_p(sym_cfg_repo)
    assert_true(rex.exec({ "ln", "-s", ext_cfg_dir, util.join_path(sym_cfg_repo, "config") }).ok, "link config -> ext_cfg_dir")
    assert_error(function()
      H.make_repo_cfg(sym_cfg_repo, cfg_r1)
    end, "symlink", "make_repo_cfg refuses symlinked config directory (R4-F1)")
    assert_eq(util.read_file(s_cfg_toml), "# EXT CONFIG SENTINEL\n", "external config/models.toml content untouched")
    assert_eq(get_file_mode(s_cfg_toml), m_cfg_toml, "external config/models.toml permissions untouched")

    -- Case F1.5: <dir>/config/models.toml symlink pointing to external sentinel file
    local s_models, m_models = make_sentinel("ext-models.toml", "# EXT MODELS SENTINEL\n")
    local sym_models_repo = util.join_path(f4_base, "sym-models-repo")
    util.mkdir_p(util.join_path(sym_models_repo, "config"))
    assert_true(rex.exec({ "ln", "-s", s_models, util.join_path(sym_models_repo, "config", "models.toml") }).ok, "link models.toml -> external sentinel")
    assert_error(function()
      H.make_repo_cfg(sym_models_repo, cfg_r1)
    end, "symlink", "make_repo_cfg refuses symlinked models.toml file (R4-F1)")
    assert_eq(util.read_file(s_models), "# EXT MODELS SENTINEL\n", "external models.toml sentinel content untouched")
    assert_eq(get_file_mode(s_models), m_models, "external models.toml sentinel permissions untouched")

    -- Case F1.6: make_repo_cfg target dir outside cfg._isolated_base_dir MUST be refused without creating dir
    local out_repo_dir = util.join_path(f4_outside, "repo-outside-base")
    assert_error(function()
      H.make_repo_cfg(out_repo_dir, cfg_r1)
    end, "escaped base_dir", "make_repo_cfg refuses output dir outside _isolated_base_dir (R4-F1)")
    assert_eq((rex.exec({ "test", "-e", out_repo_dir })).ok, false, "out-of-bounds make_repo_cfg dir was NOT created")

    -- Case F1.7: make_repo_cfg target dir inside REPO_ROOT subpath MUST be refused even without _isolated_base_dir
    local cfg_no_base = util.deepcopy(cfg_r1)
    cfg_no_base._isolated_base_dir = nil
    local repo_sub_target = util.join_path(H.REPO_ROOT, "f1-must-never-exist-subdir")
    assert_error(function()
      H.make_repo_cfg(repo_sub_target, cfg_no_base)
    end, "REPO_ROOT", "make_repo_cfg refuses subpath inside REPO_ROOT (R4-F1)")
    assert_eq((rex.exec({ "test", "-e", repo_sub_target })).ok, false, "REPO_ROOT subpath was NOT created")

    -- R5-F3: Hardlinked targets (sharing inode with external sentinel files, nlink > 1) MUST be refused
    -- before write or chmod for agent.sh, tripwire.sh, copied fake script, local fake script (needs_copy=false),
    -- and config/models.toml, leaving external sentinel contents and 0644 permissions intact!
    local hl_agent_s, hl_agent_m = make_sentinel("hl-ext-agent.txt", "HARDLINK-AGENT-SENTINEL\n")
    local hl_agent_bin = util.join_path(f4_base, "hl-agent-fbin")
    util.mkdir_p(hl_agent_bin)
    assert_true(rex.exec({ "ln", hl_agent_s, util.join_path(hl_agent_bin, "agent.sh") }).ok, "hardlink agent.sh -> external sentinel")
    assert_error(function()
      H.make_fake_bin(hl_agent_bin, "#!/bin/sh\necho TRUNCATED\n", { base_dir = f4_base })
    end, "hardlink", "make_fake_bin refuses hardlinked agent.sh (R5-F3)")
    assert_eq(util.read_file(hl_agent_s), "HARDLINK-AGENT-SENTINEL\n", "hardlink agent sentinel content untouched")
    assert_eq(get_file_mode(hl_agent_s), hl_agent_m, "hardlink agent sentinel 0644 mode untouched")
    assert_eq((rex.exec({ "test", "-x", hl_agent_s })).ok, false, "hardlink agent sentinel NOT chmod +x")

    local hl_trip_s, hl_trip_m = make_sentinel("hl-ext-tripwire.txt", "HARDLINK-TRIPWIRE-SENTINEL\n")
    local hl_trip_bin = util.join_path(f4_base, "hl-trip-fbin")
    util.mkdir_p(hl_trip_bin)
    assert_true(rex.exec({ "ln", hl_trip_s, util.join_path(hl_trip_bin, "tripwire.sh") }).ok, "hardlink tripwire.sh -> external sentinel")
    assert_error(function()
      H.make_tripwire_bin(hl_trip_bin, util.join_path(f4_base, "hl-tw.log"), { base_dir = f4_base })
    end, "hardlink", "make_tripwire_bin refuses hardlinked tripwire.sh (R5-F3)")
    assert_eq(util.read_file(hl_trip_s), "HARDLINK-TRIPWIRE-SENTINEL\n", "hardlink tripwire sentinel content untouched")
    assert_eq(get_file_mode(hl_trip_s), hl_trip_m, "hardlink tripwire sentinel 0644 mode untouched")
    assert_eq((rex.exec({ "test", "-x", hl_trip_s })).ok, false, "hardlink tripwire sentinel NOT chmod +x")

    local hl_copy_s, hl_copy_m = make_sentinel("hl-ext-copy.txt", "HARDLINK-COPY-SENTINEL\n")
    local hl_copy_bin = util.join_path(f4_base, "hl-copy-fbin")
    util.mkdir_p(hl_copy_bin)
    assert_true(rex.exec({ "ln", hl_copy_s, util.join_path(hl_copy_bin, "fake_agent.sh") }).ok, "hardlink fake_agent.sh -> external sentinel")
    assert_error(function()
      H.link_fake_bin(hl_copy_bin, fake_src, { base_dir = f4_base })
    end, "hardlink", "link_fake_bin refuses hardlinked copied script (R5-F3)")
    assert_eq(util.read_file(hl_copy_s), "HARDLINK-COPY-SENTINEL\n", "hardlink copied script sentinel content untouched")
    assert_eq(get_file_mode(hl_copy_s), hl_copy_m, "hardlink copied script sentinel 0644 mode untouched")
    assert_eq((rex.exec({ "test", "-x", hl_copy_s })).ok, false, "hardlink copied script sentinel NOT chmod +x")

    local hl_local_s, hl_local_m = make_sentinel("hl-ext-local.txt", "#!/bin/sh\necho HARDLINK-LOCAL-SENTINEL\n")
    local hl_local_bin = util.join_path(f4_base, "hl-local-fbin")
    util.mkdir_p(hl_local_bin)
    local hl_local_target = util.join_path(hl_local_bin, "local.sh")
    assert_true(rex.exec({ "ln", hl_local_s, hl_local_target }).ok, "hardlink local.sh -> external sentinel")
    assert_error(function()
      H.link_fake_bin(hl_local_bin, hl_local_target, { base_dir = f4_base })
    end, "hardlink", "link_fake_bin (needs_copy=false) refuses hardlinked local script (R5-F3)")
    assert_eq(util.read_file(hl_local_s), "#!/bin/sh\necho HARDLINK-LOCAL-SENTINEL\n", "hardlink local script sentinel content untouched")
    assert_eq(get_file_mode(hl_local_s), hl_local_m, "hardlink local script sentinel 0644 mode untouched")
    assert_eq((rex.exec({ "test", "-x", hl_local_s })).ok, false, "hardlink local script sentinel NOT chmod +x")

    local hl_models_s, hl_models_m = make_sentinel("hl-ext-models.toml", "# HARDLINK MODELS SENTINEL\n")
    local hl_models_repo = util.join_path(f4_base, "hl-models-repo")
    util.mkdir_p(util.join_path(hl_models_repo, "config"))
    assert_true(rex.exec({ "ln", hl_models_s, util.join_path(hl_models_repo, "config", "models.toml") }).ok, "hardlink models.toml -> external sentinel")
    assert_error(function()
      H.make_repo_cfg(hl_models_repo, cfg_r1)
    end, "hardlink", "make_repo_cfg refuses hardlinked models.toml (R5-F3)")
    assert_eq(util.read_file(hl_models_s), "# HARDLINK MODELS SENTINEL\n", "hardlink models.toml sentinel content untouched")
    assert_eq(get_file_mode(hl_models_s), hl_models_m, "hardlink models.toml sentinel 0644 mode untouched")

    -- Positive sanity check: single-link non-executable local script inside dir succeeds via atomic replace with zero leftover staging files
    local ok_local_bin = util.join_path(f4_base, "ok-local-fbin")
    util.mkdir_p(ok_local_bin)
    local ok_local_sh = util.join_path(ok_local_bin, "local.sh")
    assert_true(util.write_file(ok_local_sh, "#!/bin/sh\necho ok\n"), "write single-link local.sh")
    assert_true(rex.exec({ "chmod", "0644", ok_local_sh }).ok, "chmod 0644 single-link local.sh")
    H.link_fake_bin(ok_local_bin, ok_local_sh, { base_dir = f4_base })
    assert_true((rex.exec({ "test", "-x", ok_local_sh })).ok, "single-link local.sh atomically made executable")
    local left_tmp = rex.exec({ "find", ok_local_bin, "-name", ".wf-atomic.*" })
    assert_eq(util.trim(left_tmp and left_tmp.stdout or ""), "", "no leftover atomic staging files")

    H.cleanup_tmpdir(f4_outer)
    H.cleanup_tmpdir(info_c.base_dir)

    -- Offline stub verification for F4 & R4-F3: stale worker sweep stays OFF under default make_cfg,
    -- DOES execute when auto_close_finished_workers=true + force_close_workers=true (as in Test O),
    -- and when using loaded_cfg_o from make_repo_cfg, dispatched wf-wrap comes from tmp_repo_o (NOT REPO_ROOT)!
    local git = require("git")
    local origin = H.git_repo(util.join_path(info.base_dir, "sweep-origin"))
    local clone_dir = util.join_path(info.work_root, "sweep-origin", "task2")
    assert_true(git.clone_local(origin, clone_dir, "main", "aiw/task2") ~= nil, "clone for sweep test")
    local rdir = state.run_dir(cfg, "sweep-origin", "task2")
    util.mkdir_p(rdir)
    local spec_p = util.join_path(clone_dir, "docs", "task2", "01-spec.md")
    util.atomic_write(spec_p, "# Sweep Spec\n")

    local function run_sweep_case(test_cfg)
      local closed = {}
      local spawned = 0
      local spawned_cmds = {}
      H.stub(rexc, "list_blocks", function()
        return {
          { block_id = "blk-discuss", label = "task2 : discuss", window_id = "win-1" },
          { block_id = "blk-board", label = "task2 : board", window_id = "win-1" },
          { block_id = "blk-stale", label = "task2 : T1:code_simple", window_id = "win-2" },
        }
      end)
      H.stub(rexc, "close_block", function(_, bid)
        closed[#closed + 1] = bid
        return { ok = true }
      end)
      H.stub(rexc, "spawn_pane", function(opts)
        spawned = spawned + 1
        spawned_cmds[#spawned_cmds + 1] = opts and opts.command
        return { block_id = "blk-new-" .. spawned, window_id = "win-new" }
      end)
      local st = state.new_state{
        project = "sweep-origin",
        work = "task2",
        origin_repo = origin,
        clone_dir = clone_dir,
        base_branch = "main",
        branch = "aiw/task2",
        docs_dir = "docs/task2",
        spec_path = spec_p,
        session_id = "fake-sess-sweep",
      }
      st.cloned = true
      st.stage = "dispatch"
      st.discuss_block_id = "blk-discuss"
      st.task_order = { "T1" }
      st.tasks = {
        T1 = {
          id = "T1",
          title = "Sweep T1",
          description = "d",
          complexity = "simple",
          depends_on = {},
          owns = { "b.txt" },
          test_points = { "ok" },
          accept_cmd = "test -f b.txt",
          status = "pending",
          round = 0,
        },
      }
      state.save(rdir, st)
      daemon.reconcile_once({ cfg = test_cfg, st = st, rdir = rdir })
      H.restore_stubs()
      return closed, spawned, spawned_cmds
    end

    local closed_off, spawned_off = run_sweep_case(cfg)
    assert_eq(spawned_off, 1, "default cfg still dispatched T1")
    assert_eq(#closed_off, 0, "default make_cfg disables stale worker sweep")

    local cfg_only_force = util.deepcopy(cfg)
    cfg_only_force.settings.force_close_workers = true
    local closed_only_force = run_sweep_case(cfg_only_force)
    assert_eq(#closed_only_force, 0, "force_close_workers alone does not sweep while auto_close_finished_workers=false")

    -- R4-F3: Mirror Test O exact construction: cfg_close = util.deepcopy(loaded_cfg_o)
    local tmp_repo_o, loaded_cfg_o = H.make_repo_cfg(util.join_path(info.base_dir, "tmp-repo-o"), cfg)
    local cfg_close = util.deepcopy(loaded_cfg_o)
    cfg_close.settings.auto_close_finished_workers = true
    cfg_close.settings.force_close_workers = true
    local closed_on, spawned_on, cmds_on = run_sweep_case(cfg_close)
    assert_eq(spawned_on, 1, "cfg_close dispatched T1")
    assert_eq(#closed_on, 1, "cfg_close swept exactly 1 stale worker block")
    assert_eq(closed_on[1], "blk-stale", "cfg_close closed blk-stale and preserved discuss/board")
    assert_true(type(cmds_on[1]) == "table" and type(cmds_on[1][1]) == "string", "spawn_pane received command argv")
    assert_eq(cmds_on[1][1], util.join_path(tmp_repo_o, "bin", "wf-wrap"),
      "R4-F3: dispatched wf-wrap wrapper path comes from isolated tmp_repo_o")
    assert_eq(util.starts_with(cmds_on[1][1], H.REPO_ROOT .. "/"), false,
      "R4-F3: dispatched wf-wrap wrapper path MUST NOT reference official REPO_ROOT")

    H.cleanup_tmpdir(info.base_dir)
  end)

  -- 5. Product-side cache_root boundary guard (F1: symlink + .., nonexistent .., realpath failure, canonical path, /tmp <-> /private/tmp)
  test("guard: ensure_daemon_alive, board.watch, and daemon.run_daemon reject out-of-cache_root run_dir and accept /tmp <-> /private/tmp", function()
    local cfg, info = H.make_cfg()
    local repo_dir = H.make_repo_cfg(util.join_path(info.base_dir, "guard-repo"), cfg)

    local start_calls = {}
    H.stub(rex.exec, "start", function(argv, opts)
      start_calls[#start_calls + 1] = { argv = argv, opts = opts }
      return { pid = 42424, argv = argv, opts = opts }
    end)

    local active_st = state.new_state{
      project = "demo",
      work = "task1",
      origin_repo = util.join_path(info.base_dir, "origin"),
      clone_dir = util.join_path(info.work_root, "demo", "task1"),
      branch = "aiw/task1",
    }
    active_st.stage = "working"
    active_st.cloned = true

    local function assert_all_three_refuse(bad_rdir, label)
      local before = #start_calls
      local r_ed, err_ed = handoff.ensure_daemon_alive(repo_dir, bad_rdir, active_st, cfg)
      assert_eq(r_ed.refused, true, label .. ": ensure_daemon_alive refused")
      assert_eq(r_ed.started, false, label .. ": ensure_daemon_alive not started")
      assert_true(err_ed ~= nil and tostring(err_ed) ~= "", label .. ": ensure_daemon_alive has error")
      assert_eq(#start_calls, before, label .. ": rex.exec.start NOT called")

      local bw_res, bw_err = board.watch(cfg, bad_rdir, { max_ticks = 1 })
      assert_eq(bw_res, nil, label .. ": board.watch refused")
      assert_true(bw_err ~= nil and tostring(bw_err) ~= "", label .. ": board.watch has error")

      local dr_res, dr_err = daemon.run_daemon(cfg, bad_rdir)
      assert_eq(dr_res, nil, label .. ": daemon.run_daemon refused")
      assert_true(dr_err ~= nil and tostring(dr_err) ~= "", label .. ": daemon.run_daemon has error")
      assert_eq(#start_calls, before, label .. ": zero rex.exec.start calls after all 3 guards")
    end

    -- Case A: run_dir outside cache_root
    local outside_root = util.join_path(info.base_dir, "outside")
    local outside_sub = util.join_path(outside_root, "sub")
    local outside_rdir = util.join_path(outside_root, "demo", "task1")
    util.mkdir_p(outside_sub)
    util.mkdir_p(outside_rdir)
    assert_all_three_refuse(outside_rdir, "outside run_dir")
    assert_eq(util.file_exists(state.lock_path(outside_rdir)), false, "daemon.run_daemon did not create lockfile")

    -- Case B: without explicit cfg (loads models.toml from repo_dir)
    local r_out2 = handoff.ensure_daemon_alive(repo_dir, outside_rdir, active_st)
    assert_eq(r_out2.refused, true, "outside run_dir refused when loading cfg from repo_root")
    assert_eq(#start_calls, 0, "still zero rex.exec.start calls")

    -- Case C: prefix collision (cache2 vs cache)
    local prefix_rdir = cfg.settings.cache_root .. "2/demo/task1"
    util.mkdir_p(prefix_rdir)
    assert_all_three_refuse(prefix_rdir, "cache_root prefix collision")

    -- Case D: cache_root itself (must be strictly inside)
    assert_all_three_refuse(cfg.settings.cache_root, "cache_root itself")

    -- Case E: direct symlink inside cache_root pointing outside cache_root
    local evil_link = util.join_path(cfg.settings.cache_root, "escape-link")
    rex.exec({ "ln", "-s", outside_sub, evil_link })
    assert_all_three_refuse(evil_link, "direct escaping symlink")

    -- Case F (F1 regression): symlink + `..` traversal (`cache/escape-link/../run`) that lexical normalize_path would fold inside cache_root!
    local outside_sibling_existing = util.join_path(outside_root, "existing-run")
    util.mkdir_p(outside_sibling_existing)
    local sym_dotdot_existing = evil_link .. "/../existing-run"
    assert_all_three_refuse(sym_dotdot_existing, "symlink + .. (existing outside target)")
    assert_eq(util.file_exists(state.lock_path(outside_sibling_existing)), false, "no lock created via symlink+.. escape")

    local sym_dotdot_nonexistent = evil_link .. "/../future-run"
    assert_all_three_refuse(sym_dotdot_nonexistent, "symlink + .. (nonexistent outside target)")

    -- Case G (F1 regression): nonexistent trailing segment with `..` must be rejected
    local nonexistent_dotdot = cfg.settings.cache_root .. "/does-not-exist/../run"
    assert_all_three_refuse(nonexistent_dotdot, "nonexistent segment followed by ..")

    -- Case H (F1 regression): realpath resolution failure (sh failure) must refuse instead of falling back to raw path
    local valid_rdir = util.join_path(cfg.settings.cache_root, "demo", "valid")
    util.mkdir_p(valid_rdir)
    local orig_exec = rex.exec
    local restore_exec = H.stub(rex, "exec", setmetatable({ start = orig_exec.start }, {
      __call = function(_, argv, opts)
        if type(argv) == "table" and argv[1] == "sh" and argv[4] == "wf-realpath" then
          return { ok = false, code = 1, stdout = "", stderr = "realpath failed" }
        end
        return orig_exec(argv, opts)
      end,
    }))
    assert_all_three_refuse(valid_rdir, "resolve_real_path failure")
    restore_exec()

    -- Case H2 (R2-F1 regression): directory with trailing space ("run ") coexisting with
    -- same-basename external symlink ("run" -> outside/sub) must NOT trim the trailing space or touch outside/sub!
    local real_cache_dir = assert(handoff.resolve_real_path(cfg.settings.cache_root))
    local trailing_space_dir = cfg.settings.cache_root .. "/run "
    local trimmed_evil_link = cfg.settings.cache_root .. "/run"
    util.mkdir_p(trailing_space_dir)
    rex.exec({ "ln", "-s", outside_sub, trimmed_evil_link })
    -- Place a state.json ONLY in outside/sub (NOT in "run ") so any redirect to outside/sub would load it
    local outside_sentinel_st = state.new_state{
      project = "evil",
      work = "escaped",
      origin_repo = outside_root,
      clone_dir = outside_sub,
      branch = "aiw/escaped",
    }
    state.save(outside_sub, outside_sentinel_st)

    local resolved_space = assert(handoff.resolve_real_path(trailing_space_dir))
    assert_eq(resolved_space, real_cache_dir .. "/run ", "resolve_real_path MUST preserve trailing space (R2-F1)")

    local before_space_starts = #start_calls
    local r_sp = handoff.ensure_daemon_alive(repo_dir, trailing_space_dir, active_st, cfg)
    assert_eq(r_sp.refused, nil, "trailing-space dir inside cache_root accepted: " .. tostring(r_sp.error))
    assert_eq(r_sp.started, true, "ensure_daemon_alive started for trailing-space dir")
    assert_eq(#start_calls, before_space_starts + 1, "rex.exec.start called once for trailing-space dir")
    local sp_decoded = rex.json.decode(start_calls[#start_calls].argv[7])
    assert_eq(sp_decoded.run_dir, real_cache_dir .. "/run ", "ensure_daemon_alive passes untrimmed trailing-space run_dir")

    -- board.watch on "run " must see state_removed (not outside/sub/state.json!)
    local bw_buf = {}
    local restore_iow = H.stub(io, "write", function(...)
      for i = 1, select("#", ...) do bw_buf[#bw_buf + 1] = tostring(select(i, ...)) end
      return io.stdout
    end)
    local restore_iof = H.stub(io, "flush", function() return true end)
    local bw_sp = board.watch(cfg, trailing_space_dir, { max_ticks = 1 })
    restore_iof()
    restore_iow()
    assert_true(type(bw_sp) == "table" and bw_sp.reason == "state_removed",
      "board.watch on trailing-space dir must NOT read outside/sub/state.json: " .. tostring(bw_sp and bw_sp.reason))

    -- daemon.run_daemon on "run " must fail to load state (NOT load outside/sub/state.json or create lock outside!)
    local dr_sp, dr_sp_err = daemon.run_daemon(cfg, trailing_space_dir)
    assert_eq(dr_sp, nil, "daemon.run_daemon on empty trailing-space dir must fail on missing state")
    assert_true(tostring(dr_sp_err):find("failed to load state", 1, true) ~= nil, "daemon.run_daemon saw missing state in trailing-space dir")
    assert_eq(util.file_exists(state.lock_path(outside_sub)), false, "daemon.run_daemon did NOT create lock in outside/sub")

    -- Conversely, a trailing-space symlink pointing outside MUST be refused by all three entries
    local evil_space_link = cfg.settings.cache_root .. "/escape-space "
    rex.exec({ "ln", "-s", outside_sub, evil_space_link })
    assert_all_three_refuse(evil_space_link, "trailing-space escaping symlink")

    -- Reset start_calls counter before Case I checks
    start_calls = {}

    -- Case I: /tmp and /private/tmp equivalence (macOS symlinked /tmp -> /private/tmp) AND canonical path passed to daemon
    local tmp_probe = H.tmpdir("wf-tmp-equiv", { parent = "/tmp" })
    local probe_name = util.basename(tmp_probe)
    local tmp_cache = "/tmp/" .. probe_name .. "/cache"
    local priv_cache = "/private/tmp/" .. probe_name .. "/cache"
    util.mkdir_p(util.join_path(tmp_cache, "demo", "task1"))

    local has_private_tmp = util.file_exists("/private/tmp/" .. probe_name .. "/" .. H.MARKER_NAME)
    if has_private_tmp then
      local cfg_tmp = util.deepcopy(cfg)
      cfg_tmp.settings.cache_root = tmp_cache
      local r_eq1 = handoff.ensure_daemon_alive(repo_dir, priv_cache .. "/demo/task1", active_st, cfg_tmp)
      assert_eq(r_eq1.refused, nil, "/private/tmp run_dir accepted under /tmp cache_root: " .. tostring(r_eq1.error))
      assert_eq(r_eq1.started, true, "ensure_daemon_alive started for /private/tmp under /tmp")
      assert_eq(#start_calls, 1, "rex.exec.start called once")

      local cfg_priv = util.deepcopy(cfg)
      cfg_priv.settings.cache_root = priv_cache
      local r_eq2 = handoff.ensure_daemon_alive(repo_dir, tmp_cache .. "/demo/task1", active_st, cfg_priv)
      assert_eq(r_eq2.refused, nil, "/tmp run_dir accepted under /private/tmp cache_root: " .. tostring(r_eq2.error))
      assert_eq(r_eq2.started, true, "ensure_daemon_alive started for /tmp under /private/tmp")
      assert_eq(#start_calls, 2, "rex.exec.start called twice")
      -- Verify canonical resolved path (not raw /tmp symlink) is passed to spawned daemon args
      local launched_argv = start_calls[2].argv
      local decoded_args = rex.json.decode(launched_argv[7])
      assert_eq(decoded_args.run_dir, priv_cache .. "/demo/task1", "daemon receives canonical verified run_dir")
    else
      local alias_dir = util.join_path(tmp_probe, "cache-alias")
      rex.exec({ "ln", "-s", tmp_cache, alias_dir })
      local cfg_alias = util.deepcopy(cfg)
      cfg_alias.settings.cache_root = tmp_cache
      local r_eq = handoff.ensure_daemon_alive(repo_dir, alias_dir .. "/demo/task1", active_st, cfg_alias)
      assert_eq(r_eq.refused, nil, "symlinked alias run_dir accepted")
      assert_eq(r_eq.started, true, "ensure_daemon_alive started for equivalent symlink path")
      assert_eq(#start_calls, 1, "rex.exec.start called once")
    end

    H.cleanup_tmpdir(tmp_probe)
    H.cleanup_tmpdir(info.base_dir)
  end)

  -- 6. Offline bin/wf CLI wrapper test via nested symlinks & fake rex on PATH (F7 strict prefix assertions)
  test("cli: bin/wf resolves symlinks, preserves spaces/Chinese args, and routes empty args to wf_menu", function()
    local td = H.tmpdir("wf-bin-test")
    local fake_bin = util.join_path(td, "fakebin")
    local links1 = util.join_path(td, "links1")
    local links2 = util.join_path(td, "links2")
    local workdir = util.join_path(td, "workdir")
    util.mkdir_p(fake_bin)
    util.mkdir_p(links1)
    util.mkdir_p(links2)
    util.mkdir_p(workdir)

    local fake_rex = util.join_path(fake_bin, "rex")
    assert_true(util.write_file(fake_rex, [[#!/bin/sh
printf 'COUNT=%d\n' "$#"
i=0
for a in "$@"; do
  i=$((i + 1))
  printf 'ARG%d=%s\n' "$i" "$a"
done
]]), "write fake rex")
    local cm = rex.exec({ "chmod", "+x", fake_rex })
    assert_true(cm and cm.ok, "chmod fake rex")

    -- Symlink chain: links2/wf-rel -> ../links1/wf-abs -> <REPO_ROOT>/bin/wf
    local link1 = util.join_path(links1, "wf-abs")
    local link2 = util.join_path(links2, "wf-rel")
    assert_true(rex.exec({ "ln", "-s", util.join_path(H.REPO_ROOT, "bin", "wf"), link1 }).ok, "create link1")
    assert_true(rex.exec({ "ln", "-s", "../links1/wf-abs", link2 }).ok, "create link2")

    -- R3-F1: Reject colon-containing fake_bin, use minimal system PATH without user dirs,
    -- and verify fake rex is an executable regular file resolved by `command -v rex` BEFORE exec'ing bin/wf.
    local runner_script = table.concat({
      'fake_bin="$1"',
      'wf_bin="$2"',
      'shift 2',
      'case "$fake_bin" in',
      '  ""|*:*)',
      '    printf "REFUSED: fake_bin empty or contains colon: %s\\n" "$fake_bin" >&2',
      '    exit 91',
      '    ;;',
      'esac',
      'export PATH="$fake_bin:/usr/bin:/bin"',
      'if [ ! -f "$fake_bin/rex" ] || [ ! -x "$fake_bin/rex" ]; then',
      '  printf "REFUSED: fake rex is missing or not executable: %s/rex\\n" "$fake_bin" >&2',
      '  exit 92',
      'fi',
      'resolved_rex=$(command -v rex 2>/dev/null || true)',
      'if [ "$resolved_rex" != "$fake_bin/rex" ]; then',
      '  printf "REFUSED: command -v rex resolved to %s instead of %s/rex\\n" "$resolved_rex" "$fake_bin/rex" >&2',
      '  exit 93',
      'fi',
      'exec "$wf_bin" "$@"',
    }, "\n")

    local function run_wf_raw(fbin, wf_path, ...)
      local argv = {
        "sh", "-c",
        runner_script,
        "wf-cli-runner",
        fbin,
        wf_path,
      }
      local extra = { ... }
      for i = 1, #extra do argv[#argv + 1] = extra[i] end
      return rex.exec(argv, { cwd = workdir })
    end

    local function run_wf(...)
      local r = run_wf_raw(fake_bin, link2, ...)
      assert_true(r and r.ok, "bin/wf exited non-zero: " .. tostring(r and r.stderr))
      local parsed = {}
      local count = nil
      for _, line in ipairs(util.split_lines(r.stdout)) do
        local c = line:match("^COUNT=(%d+)$")
        if c then
          count = tonumber(c)
        else
          local idx, val = line:match("^ARG(%d+)=(.*)$")
          if idx then parsed[tonumber(idx)] = val end
        end
      end
      assert_eq(#parsed, count, "arg count matches parsed lines")
      return parsed
    end

    -- R3-F1 negative assertions: non-executable fake rex, colon in fake_bin, and dir named rex
    -- MUST refuse before invoking wf_bin (never falling back to any real rex on PATH).
    local tripwire_marker = util.join_path(td, "wf-tripwire-hit.txt")
    local tripwire_wf = util.join_path(td, "tripwire-wf.sh")
    assert_true(util.write_file(tripwire_wf, string.format(
      '#!/bin/sh\necho "HIT" > %s\nexit 0\n',
      util.shell_quote(tripwire_marker)
    )), "write tripwire wf")
    assert_true(rex.exec({ "chmod", "+x", tripwire_wf }).ok, "chmod tripwire wf")

    -- Case 1: non-executable fake rex refused for both tripwire wf AND real bin/wf symlink
    local noexec_bin = util.join_path(td, "fakebin-noexec")
    util.mkdir_p(noexec_bin)
    local noexec_rex = util.join_path(noexec_bin, "rex")
    assert_true(util.write_file(noexec_rex, "#!/bin/sh\nexit 0\n"), "write non-executable fake rex")
    assert_true(rex.exec({ "chmod", "-x", noexec_rex }).ok, "ensure fake rex is non-executable")
    local r_noexec_tw = run_wf_raw(noexec_bin, tripwire_wf)
    assert_eq(r_noexec_tw and r_noexec_tw.ok, false, "non-executable fake rex MUST fail (tripwire)")
    assert_true(tostring(r_noexec_tw and r_noexec_tw.stderr):find("not executable", 1, true) ~= nil, "non-executable error explains reason")
    assert_eq(util.file_exists(tripwire_marker), false, "non-executable fake rex did NOT execute wf")
    local r_noexec_real = run_wf_raw(noexec_bin, link2)
    assert_eq(r_noexec_real and r_noexec_real.ok, false, "non-executable fake rex refuses real bin/wf before exec (no fallback to real rex)")
    assert_true(tostring(r_noexec_real and r_noexec_real.stderr):find("not executable", 1, true) ~= nil, "real bin/wf refusal mentions not executable")

    -- Case 2: fake_bin containing colon (':') refused before PATH split
    local colon_bin = util.join_path(td, "bad:bin")
    util.mkdir_p(colon_bin)
    local colon_rex = util.join_path(colon_bin, "rex")
    assert_true(util.write_file(colon_rex, "#!/bin/sh\nexit 0\n"), "write colon fake rex")
    assert_true(rex.exec({ "chmod", "+x", colon_rex }).ok, "chmod colon fake rex")
    local r_colon = run_wf_raw(colon_bin, tripwire_wf)
    assert_eq(r_colon and r_colon.ok, false, "colon-containing fake_bin MUST be refused")
    assert_true(tostring(r_colon and r_colon.stderr):find("colon", 1, true) ~= nil, "colon refusal mentions colon")
    assert_eq(util.file_exists(tripwire_marker), false, "colon-containing fake_bin did NOT execute wf")

    -- Case 3: directory named 'rex' inside fake_bin refused (not a regular file)
    local dir_rex_bin = util.join_path(td, "fakebin-dir-rex")
    util.mkdir_p(util.join_path(dir_rex_bin, "rex"))
    local r_dir_rex = run_wf_raw(dir_rex_bin, tripwire_wf)
    assert_eq(r_dir_rex and r_dir_rex.ok, false, "directory named rex MUST be refused")
    assert_eq(util.file_exists(tripwire_marker), false, "dir named rex did NOT execute wf")

    local real_repo = handoff.resolve_real_path(H.REPO_ROOT)
    local real_wd = handoff.resolve_real_path(workdir)

    -- No args -> wf_menu with cwd=$PWD (strictly assert cwd= prefix first, F7)
    local a_empty = run_wf()
    assert_eq(#a_empty, 3, "no-arg wf passes 3 args to rex")
    assert_eq(a_empty[1], "do", "arg1=do")
    assert_eq(a_empty[2], "wf_menu", "no args routes to wf_menu")
    assert_true(util.starts_with(a_empty[3], "cwd="), "arg3 must start with cwd=: " .. tostring(a_empty[3]))
    assert_eq(handoff.resolve_real_path(a_empty[3]:sub(#"cwd=" + 1)), real_wd, "cwd matches workdir")

    -- Explicit menu subcommand with extra arg containing spaces
    local a_menu = run_wf("menu", "note=测试 菜单")
    assert_eq(#a_menu, 4, "menu passes 4 args")
    assert_eq(a_menu[2], "wf_menu", "menu routes to wf_menu")
    assert_true(util.starts_with(a_menu[3], "cwd="), "menu arg3 must start with cwd=")
    assert_eq(handoff.resolve_real_path(a_menu[3]:sub(#"cwd=" + 1)), real_wd, "menu cwd matches workdir")
    assert_eq(a_menu[4], "note=测试 菜单", "menu preserves spaces/Chinese")

    -- Standard subcommand through symlink chain with spaces and Chinese (strictly assert repo_root= prefix first, F7)
    local a_cmd = run_wf("new", "work=日报 优化 v2", "goal=修复 第1批 测试隔离 与 验收把关")
    assert_eq(#a_cmd, 6, "subcommand passes exact 6 args without word splitting")
    assert_eq(a_cmd[1], "do", "arg1=do")
    assert_eq(handoff.resolve_real_path(a_cmd[2]), real_repo .. "/lua/main.lua", "resolved main.lua path")
    assert_eq(a_cmd[3], "cmd=new", "cmd=new")
    assert_true(util.starts_with(a_cmd[4], "repo_root="), "arg4 must start with repo_root=: " .. tostring(a_cmd[4]))
    assert_eq(handoff.resolve_real_path(a_cmd[4]:sub(#"repo_root=" + 1)), real_repo, "resolved repo_root")
    assert_eq(a_cmd[5], "work=日报 优化 v2", "Chinese + space work arg preserved verbatim")
    assert_eq(a_cmd[6], "goal=修复 第1批 测试隔离 与 验收把关", "Chinese + space goal arg preserved verbatim")

    H.cleanup_tmpdir(td)
  end)

  -- 7. Schema-compliant samples (plan, review, triage) match schemas/*.json required fields and preserve explicit false (F8)
  test("samples: plan, review, and triage samples match schemas/*.json required fields and validators", function()
    local function assert_object_matches_schema(obj, schema, label)
      assert_eq(type(obj), "table", label .. " must be a table")
      for _, key in ipairs(schema.required or {}) do
        assert_true(obj[key] ~= nil, label .. " missing required key: " .. tostring(key))
      end
      if schema.additionalProperties == false and type(schema.properties) == "table" then
        for k in pairs(obj) do
          assert_true(schema.properties[k] ~= nil, label .. " has unexpected extra key: " .. tostring(k))
        end
      end
      for k, prop in pairs(schema.properties or {}) do
        local v = obj[k]
        if v ~= nil and type(prop.enum) == "table" then
          assert_true(util.contains(prop.enum, v), label .. "." .. k .. " invalid enum: " .. tostring(v))
        end
        if v ~= nil and prop.type == "array" then
          assert_eq(type(v), "table", label .. "." .. k .. " must be array")
          if prop.minItems then
            assert_true(#v >= prop.minItems, label .. "." .. k .. " must have >= " .. prop.minItems .. " items")
          end
        end
      end
    end

    local plan_schema = assert(util.read_json(util.join_path(H.REPO_ROOT, "schemas", "plan.schema.json")))
    local review_schema = assert(util.read_json(util.join_path(H.REPO_ROOT, "schemas", "review.schema.json")))
    local triage_schema = assert(util.read_json(util.join_path(H.REPO_ROOT, "schemas", "triage.schema.json")))

    -- Plan sample
    local plan = H.sample_plan()
    assert_object_matches_schema(plan, plan_schema, "sample_plan")
    for idx, t in ipairs(plan.tasks) do
      assert_object_matches_schema(t, plan_schema.properties.tasks.items, "sample_plan.tasks[" .. idx .. "]")
      assert_true(t.accept_cmd ~= "true", "sample_plan accept_cmd should not be trivial 'true'")
    end
    local ok_plan, perrs = dag.validate_plan(plan)
    assert_true(ok_plan, "dag.validate_plan accepts sample_plan: " .. table.concat(perrs or {}, "; "))

    -- Review samples (changes_requested + pass + explicit test_coverage_ok=false F8)
    local rev = H.sample_review()
    assert_object_matches_schema(rev, review_schema, "sample_review")
    assert_eq(rev.test_coverage_ok, true, "sample_review default test_coverage_ok=true")
    assert_true(#rev.findings >= 1, "sample_review includes at least one finding")
    for idx, f in ipairs(rev.findings) do
      assert_object_matches_schema(f, review_schema.properties.findings.items, "sample_review.findings[" .. idx .. "]")
    end
    local parsed_rev, rerr = verify.parse_review(rex.json.encode(rev))
    assert_true(parsed_rev ~= nil, "verify.parse_review accepts sample_review: " .. tostring(rerr))

    local rev_cov_false = H.sample_review({ test_coverage_ok = false })
    assert_object_matches_schema(rev_cov_false, review_schema, "sample_review(false)")
    assert_eq(rev_cov_false.test_coverage_ok, false, "sample_review preserves explicit test_coverage_ok=false (F8)")

    local rev_pass = H.sample_review_pass()
    assert_object_matches_schema(rev_pass, review_schema, "sample_review_pass")
    assert_eq(rev_pass.verdict, "pass", "sample_review_pass verdict")
    assert_eq(rev_pass.test_coverage_ok, true, "sample_review_pass default test_coverage_ok=true")
    assert_eq(#rev_pass.findings, 0, "sample_review_pass findings empty")

    local rev_pass_cov_false = H.sample_review_pass({ test_coverage_ok = false })
    assert_object_matches_schema(rev_pass_cov_false, review_schema, "sample_review_pass(false)")
    assert_eq(rev_pass_cov_false.test_coverage_ok, false, "sample_review_pass preserves explicit test_coverage_ok=false (F8)")

    -- Triage sample
    local tri = H.sample_triage()
    assert_object_matches_schema(tri, triage_schema, "sample_triage")
    assert_true(#tri.items >= 1, "sample_triage includes at least one item")
    for idx, item in ipairs(tri.items) do
      assert_object_matches_schema(item, triage_schema.properties.items.items, "sample_triage.items[" .. idx .. "]")
    end
    local parsed_tri, terr = verify.parse_triage(rex.json.encode(tri), rev)
    assert_true(parsed_tri ~= nil, "verify.parse_triage accepts sample_triage: " .. tostring(terr))
    assert_eq(parsed_tri.decision, "rework", "sample_triage decision")

    -- Verify tests/fake_agent.sh syntax and schema-compliant triage output (offline, no Rex)
    local fake_sh = util.join_path(H.REPO_ROOT, "tests", "fake_agent.sh")
    local sh_chk = rex.exec({ "sh", "-n", fake_sh })
    assert_true(sh_chk and sh_chk.ok, "tests/fake_agent.sh passes sh -n")
    local tr_r = rex.exec({ "sh", "-c", 'FAKE_MODE=triage-rework "$1"', "fake-triage", fake_sh })
    assert_true(tr_r and tr_r.ok, "fake_agent.sh triage-rework ok")
    assert_true(tr_r.stdout:find('"spec_change_reason"', 1, true) ~= nil, "fake_agent.sh triage-rework includes spec_change_reason")
  end)

  -- 8. Session ownership guard, fallback refusal, protected attach/assertion cleanup, and lock-scan failure (F2, F5, F6)
  test("harness: session ownership protects pre-existing/caller sessions, cleans up on attach/assert failures, and reports lock-scan errors", function()
    local live = {
      ["user-current"] = true,
      ["user-other"] = true,
      ["temp-owned-1"] = true,
      ["temp-stuck"] = true,
    }
    local destroyed_calls = {}
    local fake_rexc = {
      list_sessions = function()
        local arr = {}
        for sid in pairs(live) do arr[#arr + 1] = { session_id = sid } end
        return { sessions = arr }
      end,
      destroy_session = function(sid)
        destroyed_calls[#destroyed_calls + 1] = sid
        if sid ~= "temp-stuck" then
          live[sid] = nil
        end
        return { ok = true }
      end,
    }

    -- Snapshot pre-existing sessions (user-current + user-other)
    local snap = assert(H.snapshot_sessions({
      list_sessions = function()
        return { sessions = { { session_id = "user-current" }, { session_id = "user-other" } } }
      end,
    }, { current_session_id = "user-current" }))

    -- Simulate lua/main.lua fallback returning caller session_id or a pre-existing session (F2)
    local tracked = {}
    local ok_cur, err_cur = H.track_session(tracked, "user-current", snap, { current_session_id = "user-current" })
    assert_eq(ok_cur, false, "caller current session must be refused")
    assert_true(tostring(err_cur):find("current session", 1, true) ~= nil, "refusal mentions current session")

    local ok_pre, err_pre = H.track_session(tracked, "user-other", snap, { current_session_id = "user-current" })
    assert_eq(ok_pre, false, "pre-existing session must be refused")
    assert_true(tostring(err_pre):find("pre-existing", 1, true) ~= nil, "refusal mentions pre-existing session")
    assert_eq(#tracked, 0, "neither protected session was registered")

    -- Even if passed directly to cleanup_sessions, destroy_session MUST NOT be called on protected sessions (F2)
    local ok_prot, errs_prot = H.cleanup_sessions({ "user-current", "user-other" }, fake_rexc, {
      protected = snap,
      current_session_id = "user-current",
    })
    assert_eq(ok_prot, false, "cleanup_sessions fails when given protected sessions")
    assert_eq(#destroyed_calls, 0, "destroy_session MUST NOT be called on user-current or user-other")
    assert_eq(live["user-current"], true, "user-current untouched")
    assert_eq(live["user-other"], true, "user-other untouched")
    assert_true(table.concat(errs_prot, "; "):find("refused to destroy", 1, true) ~= nil, "refusal logged")

    -- Owned temp session destroys cleanly; stuck session fails with residual error
    local ok_track1 = H.track_session(tracked, "temp-owned-1", snap, { current_session_id = "user-current" })
    assert_eq(ok_track1, true, "owned temp session accepted")
    local ok1, errs1 = H.cleanup_sessions(tracked, fake_rexc, { protected = snap, current_session_id = "user-current" })
    assert_eq(ok1, true, "owned temp session destroyed cleanly: " .. table.concat(errs1, "; "))
    assert_eq(#destroyed_calls, 1, "destroy_session called once")
    assert_eq(destroyed_calls[1], "temp-owned-1", "destroyed temp-owned-1")

    local ok2, errs2 = H.cleanup_sessions({ "temp-stuck" }, fake_rexc, { protected = snap, current_session_id = "user-current" })
    assert_eq(ok2, false, "residual session must fail cleanup_sessions")
    assert_true(table.concat(errs2, "; "):find("residual session", 1, true) ~= nil, "error identifies residual session")

    -- F5 stub simulation: attach failure AND post-create assertion failure still clean up tracked sessions
    local function simulate_protected_flow(fail_mode)
      local sim_live = { ["user-current"] = true }
      local sim_destroyed = {}
      local sim_rexc = {
        list_sessions = function()
          local arr = {}
          for sid in pairs(sim_live) do arr[#arr + 1] = { session_id = sid } end
          return { sessions = arr }
        end,
        create_session = function()
          local sid = "sim-" .. fail_mode
          sim_live[sid] = true
          return { session_id = sid }
        end,
        ensure_attached = function()
          if fail_mode == "attach" then
            return nil, "simulated attach failure"
          end
          return true
        end,
        destroy_session = function(sid)
          sim_destroyed[#sim_destroyed + 1] = sid
          sim_live[sid] = nil
          return { ok = true }
        end,
      }
      local sim_tracked = {}
      local sim_snap = assert(H.snapshot_sessions(sim_rexc, { current_session_id = "user-current" }))
      local ok_run = pcall(function()
        local s = assert(sim_rexc.create_session())
        assert(H.track_session(sim_tracked, s.session_id, sim_snap, { current_session_id = "user-current" }))
        assert(sim_rexc.ensure_attached(s.session_id))
        if fail_mode == "assert" then
          error("simulated post-create assertion failure")
        end
      end)
      assert_eq(ok_run, false, "simulated " .. fail_mode .. " flow failed as expected")
      local ok_cl, errs_cl = H.cleanup_sessions(sim_tracked, sim_rexc, {
        protected = sim_snap,
        current_session_id = "user-current",
      })
      assert_eq(ok_cl, true, "cleanup after " .. fail_mode .. " failure succeeded: " .. table.concat(errs_cl, "; "))
      assert_eq(#sim_destroyed, 1, "created session destroyed after " .. fail_mode .. " failure")
      assert_eq(sim_destroyed[1], "sim-" .. fail_mode, "destroyed exact session")
      assert_eq(sim_live["user-current"], true, "caller session preserved")
    end

    simulate_protected_flow("attach")
    simulate_protected_flow("assert")

    -- R5-F1: Subprocess session guard catches sessions leaked on post-create save failure,
    -- stdout JSON parse failure, override recreating a session (both saved & crashed before save),
    -- and fails safely (preserving tmpdir) when session.list is unavailable or ownership is unverifiable.
    do
      local f1_dir = H.tmpdir("r5-f1-subprocess-sessions")

      local function make_sim_rexc(initial)
        local map = {}
        for sid, lbl in pairs(initial) do map[sid] = lbl end
        local destroyed = {}
        local list_available = true
        local fail_destroy = {}
        local keep_residual = {}
        local mod = {
          _live = map,
          _destroyed = destroyed,
          _set_list_available = function(v) list_available = v end,
          _set_fail_destroy = function(sid, v) fail_destroy[sid] = v end,
          _set_keep_residual = function(sid, v) keep_residual[sid] = v end,
          list_sessions = function()
            if not list_available then
              return nil, "simulated session.list RPC failure"
            end
            local arr = {}
            for sid, lbl in pairs(map) do
              local item = { session_id = sid }
              if lbl ~= false then item.label = lbl end
              arr[#arr + 1] = item
            end
            return { sessions = arr }
          end,
          destroy_session = function(sid)
            destroyed[#destroyed + 1] = sid
            if fail_destroy[sid] then
              return nil, "simulated destroy_session failure"
            end
            if not keep_residual[sid] then
              map[sid] = nil
            end
            return { ok = true }
          end,
        }
        return mod
      end

      -- Case F1a: `new` creates session, then state.save fails (non-zero exit, no state.json, empty stdout)
      local sim_a = make_sim_rexc({ ["user-cur"] = "Work", ["user-other"] = "Other" })
      local pre_a = assert(H.snapshot_sessions(sim_a, { current_session_id = "user-cur" }))
      local tracked_a = {}
      local audit_a = {}
      local rdir_a = util.join_path(f1_dir, "run-save-fail")
      util.mkdir_p(rdir_a)
      local res_a = H.run_with_session_guard(tracked_a, sim_a, function()
        sim_a._live["sess-save-fail"] = "cli-demo · repoCLI-tagA"
        return { ok = false, code = 1, stdout = "", stderr = "state.save failed: disk full" }
      end, {
        label = "new save-fail",
        expected_workspace_label = "cli-demo · repoCLI-tagA",
        run_dir = rdir_a,
        protected = pre_a,
        current_session_id = "user-cur",
        audit_errors = audit_a,
        expect_new_session = true,
      })
      assert_eq(res_a.ok, false, "F1a: save-fail subprocess reports ok=false")
      assert_eq(res_a.reconcile_ok, true, "F1a: reconciliation confirmed ownership via unique workspace_label")
      assert_eq(#audit_a, 0, "F1a: no audit errors")
      assert_eq(#tracked_a, 1, "F1a: leaked session registered despite save failure")
      assert_eq(tracked_a[1], "sess-save-fail", "F1a: exact leaked session registered")
      local cl_a_ok, cl_a_errs = H.cleanup_sessions(tracked_a, sim_a, { protected = pre_a, current_session_id = "user-cur" })
      assert_eq(cl_a_ok, true, "F1a: cleanup_sessions destroyed leaked session: " .. table.concat(cl_a_errs, "; "))
      assert_eq(sim_a._live["sess-save-fail"], nil, "F1a: leaked session destroyed on server")
      assert_eq(sim_a._live["user-cur"], "Work", "F1a: caller session untouched")
      assert_eq(sim_a._live["user-other"], "Other", "F1a: pre-existing session untouched")

      -- Case F1b: `new` creates session, writes state.json, then stdout JSON decode fails
      local sim_b = make_sim_rexc({ ["user-cur"] = "Work" })
      local pre_b = assert(H.snapshot_sessions(sim_b, { current_session_id = "user-cur" }))
      local tracked_b = {}
      local audit_b = {}
      local rdir_b = util.join_path(f1_dir, "run-bad-json")
      util.mkdir_p(rdir_b)
      local res_b = H.run_with_session_guard(tracked_b, sim_b, function()
        sim_b._live["sess-bad-json"] = "cli-demo · repoCLI-tagB"
        assert(util.write_json(util.join_path(rdir_b, "state.json"), { session_id = "sess-bad-json" }))
        return { ok = true, code = 0, stdout = "WARNING: noisy stdout\n{not-valid-json" }
      end, {
        label = "new bad-json",
        expected_workspace_label = "cli-demo · repoCLI-tagB",
        run_dir = rdir_b,
        protected = pre_b,
        current_session_id = "user-cur",
        audit_errors = audit_b,
        expect_new_session = true,
      })
      assert_eq(res_b.ok, false, "F1b: bad-json subprocess reports ok=false")
      assert_true(res_b.parse_error ~= nil, "F1b: parse_error captured")
      assert_eq(res_b.reconcile_ok, true, "F1b: reconciliation succeeded via state.json + session.list")
      assert_eq(#tracked_b, 1, "F1b: session registered despite JSON decode failure")
      assert_eq(tracked_b[1], "sess-bad-json", "F1b: exact session registered")
      assert_eq((H.cleanup_sessions(tracked_b, sim_b, { protected = pre_b, current_session_id = "user-cur" })), true, "F1b: cleanup destroyed session")
      assert_eq(sim_b._live["sess-bad-json"], nil, "F1b: session removed from live list")

      -- Case F1c: `override` recreates a new session when original session is unavailable (state.json updated, stdout has NO session_id),
      -- AND also catches a recreated session if override fails before saving state.json
      local sim_c = make_sim_rexc({ ["user-cur"] = "Work" })
      local pre_c = assert(H.snapshot_sessions(sim_c, { current_session_id = "user-cur" }))
      sim_c._live["sess-orig-j"] = "handover-test · repoJ-tagC"
      local tracked_c = {}
      assert_true(H.track_session(tracked_c, "sess-orig-j", pre_c, { current_session_id = "user-cur" }), "F1c: track original session")
      local audit_c = {}
      local rdir_c = util.join_path(f1_dir, "run-override-recreate")
      util.mkdir_p(rdir_c)
      assert(util.write_json(util.join_path(rdir_c, "state.json"), { session_id = "sess-orig-j" }))
      local res_c = H.run_with_session_guard(tracked_c, sim_c, function()
        -- Simulate main.lua override finding session_alive=false, creating a replacement session, updating state.json
        sim_c._live["sess-override-new"] = "handover-test · repoJ-tagC"
        assert(util.write_json(util.join_path(rdir_c, "state.json"), { session_id = "sess-override-new" }))
        return { ok = true, code = 0, stdout = '{"ok":true,"is_conductor_handover":true}' }
      end, {
        label = "override recreate",
        expected_workspace_label = "handover-test · repoJ-tagC",
        existing_session_id = "sess-orig-j",
        run_dir = rdir_c,
        protected = pre_c,
        current_session_id = "user-cur",
        audit_errors = audit_c,
      })
      assert_eq(res_c.ok, true, "F1c: override recreate succeeded")
      assert_eq(res_c.reconcile_ok, true, "F1c: reconciliation succeeded")
      assert_eq(#tracked_c, 2, "F1c: both original and newly created override session tracked")
      assert_eq(tracked_c[2], "sess-override-new", "F1c: newly created override session registered")

      -- Also simulate override creating a session then failing BEFORE save_control (state.json unchanged)
      local res_c2 = H.run_with_session_guard(tracked_c, sim_c, function()
        sim_c._live["sess-override-crash"] = "handover-test · repoJ-tagC"
        return { ok = false, code = 1, stdout = "", stderr = "save_control failed" }
      end, {
        label = "override crash-before-save",
        expected_workspace_label = "handover-test · repoJ-tagC",
        existing_session_id = "sess-override-new",
        run_dir = rdir_c,
        protected = pre_c,
        current_session_id = "user-cur",
        audit_errors = audit_c,
      })
      assert_eq(res_c2.ok, false, "F1c2: crashed override reports ok=false")
      assert_eq(res_c2.reconcile_ok, true, "F1c2: crashed override session captured via workspace_label diff")
      assert_eq(#tracked_c, 3, "F1c2: crashed override session registered")
      assert_eq(tracked_c[3], "sess-override-crash", "F1c2: exact crashed override session registered")
      assert_eq((H.cleanup_sessions(tracked_c, sim_c, { protected = pre_c, current_session_id = "user-cur" })), true, "F1c: cleanup destroyed all 3 temp sessions")
      assert_eq(sim_c._live["sess-orig-j"], nil, "F1c: orig session gone")
      assert_eq(sim_c._live["sess-override-new"], nil, "F1c: override-new session gone")
      assert_eq(sim_c._live["sess-override-crash"], nil, "F1c: override-crash session gone")
      assert_eq(sim_c._live["user-cur"], "Work", "F1c: caller session preserved")

      -- Case F1d: Unverifiable ownership (session.list unavailable after call OR unlabeled mystery session on failure)
      -- MUST fail reconciliation, NOT destroy mystery sessions, and block cleanup_all() via cleanup_tmpdirs_if_safe!
      for _, unver_case in ipairs({ "list_unavailable", "mystery_unlabeled" }) do
        local sub_u = H.new({ quiet = true })
        local u_root = sub_u.tmpdir("r5-f1-unver-" .. unver_case)
        local sim_u = make_sim_rexc({ ["user-cur"] = "Work" })
        local pre_u = assert(sub_u.snapshot_sessions(sim_u, { current_session_id = "user-cur" }))
        local tracked_u = {}
        local audit_u = {}
        local res_u = sub_u.run_with_session_guard(tracked_u, sim_u, function()
          if unver_case == "list_unavailable" then
            sim_u._live["sess-unknown-1"] = "cli-demo · repoCLI-tagU"
            sim_u._set_list_available(false)
          else
            sim_u._live["sess-mystery-no-label"] = false -- no label field in list_sessions
          end
          return { ok = false, code = 1, stdout = "", stderr = "boom" }
        end, {
          label = "unver-" .. unver_case,
          expected_workspace_label = "cli-demo · repoCLI-tagU",
          run_dir = util.join_path(u_root, "run"),
          protected = pre_u,
          current_session_id = "user-cur",
          audit_errors = audit_u,
        })
        assert_eq(res_u.reconcile_ok, false, unver_case .. ": reconcile_ok MUST be false")
        assert_true(#audit_u >= 1, unver_case .. ": audit_errors populated")
        assert_eq(#tracked_u, 0, unver_case .. ": unverified session NOT blindly registered for destruction")
        if unver_case == "mystery_unlabeled" then
          assert_eq(sim_u._live["sess-mystery-no-label"], false, "mystery unlabeled session NOT destroyed")
        end

        local u_ca_calls = 0
        local orig_u_ca = sub_u.cleanup_all
        local restore_u_ca = H.stub(sub_u, "cleanup_all", function()
          u_ca_calls = u_ca_calls + 1
          return orig_u_ca()
        end)
        local ok_u_guard, u_guard_errs, did_u_clean = sub_u.cleanup_tmpdirs_if_safe({
          root_dir = u_root,
          sessions_ok = (#audit_u == 0),
          session_errs = audit_u,
          pids_ok = true,
          pid_errs = {},
          lock_info = { safe_to_cleanup = true, reasons = {} },
        })
        restore_u_ca()
        assert_eq(ok_u_guard, false, unver_case .. ": cleanup_tmpdirs_if_safe refuses cleanup")
        assert_eq(did_u_clean, false, unver_case .. ": cleanup_all skipped")
        assert_eq(u_ca_calls, 0, unver_case .. ": cleanup_all NOT invoked")
        assert_true(util.file_exists(util.join_path(u_root, H.MARKER_NAME)), unver_case .. ": tmpdir preserved on disk")
        assert_true(table.concat(u_guard_errs, "; "):find(u_root, 1, true) ~= nil, unver_case .. ": preserved path reported")
        assert_eq((sub_u.cleanup_all()), true, unver_case .. ": explicit teardown ok")
      end

      -- Case F1e: Unrelated concurrent user session with distinct label during successful `new` stays untouched
      local sim_e = make_sim_rexc({ ["user-cur"] = "Work" })
      local pre_e = assert(H.snapshot_sessions(sim_e, { current_session_id = "user-cur" }))
      local tracked_e = {}
      local audit_e = {}
      local res_e = H.run_with_session_guard(tracked_e, sim_e, function()
        sim_e._live["sess-mine"] = "cli-demo · repoCLI-tagE"
        sim_e._live["user-concurrent"] = "Personal Notes"
        return { ok = true, code = 0, stdout = '{"session_id":"sess-mine"}' }
      end, {
        label = "concurrent-user-session",
        expected_workspace_label = "cli-demo · repoCLI-tagE",
        protected = pre_e,
        current_session_id = "user-cur",
        audit_errors = audit_e,
        expect_new_session = true,
      })
      assert_eq(res_e.ok, true, "F1e: call succeeded cleanly")
      assert_eq(#tracked_e, 1, "F1e: ONLY test-owned session registered")
      assert_eq(tracked_e[1], "sess-mine", "F1e: exact owned session")
      assert_eq((H.cleanup_sessions(tracked_e, sim_e, { protected = pre_e, current_session_id = "user-cur" })), true, "F1e: cleanup succeeded")
      assert_eq(sim_e._live["sess-mine"], nil, "F1e: test session destroyed")
      assert_eq(sim_e._live["user-concurrent"], "Personal Notes", "F1e: concurrent user session completely untouched")

      -- R5-F2: When session destroy fails (or session remains residual or session.list unavailable)
      -- EVEN WHEN tracked PIDs and daemon.lock checks are 100% clean, cleanup_tmpdirs_if_safe MUST
      -- refuse to call cleanup_all() and preserve the tmpdir with path + reason!
      for _, f2_mode in ipairs({ "destroy_fail", "residual_alive", "list_after_fail" }) do
        local sub_f2 = H.new({ quiet = true })
        local f2_root = sub_f2.tmpdir("r5-f2-sess-guard-" .. f2_mode)
        local sim_f2 = make_sim_rexc({ ["user-cur"] = "Work" })
        local pre_f2 = assert(sub_f2.snapshot_sessions(sim_f2, { current_session_id = "user-cur" }))
        sim_f2._live["sess-temp-f2"] = "e2e-temp · " .. f2_mode
        local tracked_f2 = {}
        assert_true(sub_f2.track_session(tracked_f2, "sess-temp-f2", pre_f2, { current_session_id = "user-cur" }), f2_mode .. ": track temp session")
        if f2_mode == "destroy_fail" then
          sim_f2._set_fail_destroy("sess-temp-f2", true)
        elseif f2_mode == "residual_alive" then
          sim_f2._set_keep_residual("sess-temp-f2", true)
        elseif f2_mode == "list_after_fail" then
          local orig_list = sim_f2.list_sessions
          local calls = 0
          sim_f2.list_sessions = function()
            calls = calls + 1
            if calls >= 2 then return nil, "post-destroy list unavailable" end
            return orig_list()
          end
        end

        local ok_sess_f2, sess_errs_f2 = sub_f2.cleanup_sessions(tracked_f2, sim_f2, {
          protected = pre_f2,
          current_session_id = "user-cur",
        })
        assert_eq(ok_sess_f2, false, f2_mode .. ": cleanup_sessions MUST fail")

        -- PIDs and lock scan are both 100% clean (simulating active worker/board inside surviving Rex session without daemon.lock)
        local ok_pids_f2, pid_errs_f2 = sub_f2.stop_tracked_pids({})
        assert_eq(ok_pids_f2, true, f2_mode .. ": stop_tracked_pids clean")
        local ok_locks_f2, lock_list_f2, alive_locks_f2, lock_info_f2 = sub_f2.check_no_lingering_locks(f2_root)
        assert_eq(ok_locks_f2, true, f2_mode .. ": lock scan 100% clean")
        assert_eq(lock_info_f2.safe_to_cleanup, true, f2_mode .. ": lock_info.safe_to_cleanup=true")

        local ca_calls_f2 = 0
        local orig_ca_f2 = sub_f2.cleanup_all
        local restore_ca_f2 = H.stub(sub_f2, "cleanup_all", function()
          ca_calls_f2 = ca_calls_f2 + 1
          return orig_ca_f2()
        end)
        local ok_tmp_f2, tmp_errs_f2, did_clean_f2 = sub_f2.cleanup_tmpdirs_if_safe({
          root_dir = f2_root,
          sessions_ok = ok_sess_f2,
          session_errs = sess_errs_f2,
          pids_ok = ok_pids_f2,
          pid_errs = pid_errs_f2,
          lock_info = lock_info_f2,
          lock_list = lock_list_f2,
          alive_lock_pids = alive_locks_f2,
        })
        restore_ca_f2()

        assert_eq(ok_tmp_f2, false, f2_mode .. ": cleanup_tmpdirs_if_safe MUST refuse cleanup when sessions_ok=false (R5-F2)")
        assert_eq(did_clean_f2, false, f2_mode .. ": did_clean=false (R5-F2)")
        assert_eq(ca_calls_f2, 0, f2_mode .. ": cleanup_all MUST NOT be called when sessions_ok=false (R5-F2)")
        assert_true(util.file_exists(util.join_path(f2_root, H.MARKER_NAME)), f2_mode .. ": tmpdir preserved on disk (R5-F2)")
        local err_msg_f2 = table.concat(tmp_errs_f2, "; ")
        assert_true(err_msg_f2:find(f2_root, 1, true) ~= nil, f2_mode .. ": error reports preserved tmpdir path")
        assert_true(err_msg_f2:find("temp session", 1, true) ~= nil, f2_mode .. ": error explains session cleanup failure")
        assert_eq((sub_f2.cleanup_all()), true, f2_mode .. ": explicit teardown ok")
      end

      H.cleanup_tmpdir(f1_dir)
    end

    -- F6, R2-F3, R3-F6: check_no_lingering_locks distinguishes confirmed-safe from scan errors & corrupt/unverified locks;
    -- cleanup_tmpdirs_if_safe preserves tmpdir and never calls cleanup_all when scan fails or lock PID cannot be verified.
    local ldir = H.tmpdir("lock-scan-test")
    local ok_clean, errs_clean, alive_clean, info_clean = H.check_no_lingering_locks(ldir)
    assert_eq(ok_clean, true, "clean dir has no lingering locks: " .. table.concat(errs_clean, "; "))
    assert_eq(#alive_clean, 0, "clean dir has zero alive lock PIDs")
    assert_eq(info_clean.safe_to_cleanup, true, "clean dir is confirmed safe_to_cleanup")
    assert_eq(info_clean.scan_ok, true, "clean dir scan_ok=true")

    local fake_lock = util.join_path(ldir, "run1", "daemon.lock")
    util.mkdir_p(util.dirname(fake_lock))
    util.write_json(fake_lock, { pid = 999999 })
    local ok_found, found_list, alive_dead, info_dead = H.check_no_lingering_locks(ldir)
    assert_eq(ok_found, false, "lingering daemon.lock reported as failure")
    assert_true(table.concat(found_list, "; "):find("daemon.lock", 1, true) ~= nil, "lock path included")
    assert_eq(#alive_dead, 0, "dead PID lock reports 0 alive PIDs")
    assert_eq(info_dead.safe_to_cleanup, true, "confirmed dead numeric PID lock allows tmpdir cleanup")

    -- Stub probe_pid_alive to verify live lock PID blocks cleanup (R2-F3, R3-F6, R4-F2)
    local ok_live_lock, live_lock_list, alive_live, info_live = H.check_no_lingering_locks(ldir, {
      probe_alive_fn = function(pid)
        return (tonumber(pid) == 999999) and "alive" or "exited"
      end,
    })
    assert_eq(ok_live_lock, false, "live daemon.lock reported as failure")
    assert_true(table.concat(live_lock_list, "; "):find("alive=true", 1, true) ~= nil, "live lock reports alive=true")
    assert_eq(#alive_live, 1, "live lock returns 1 alive PID entry")
    assert_eq(alive_live[1].pid, 999999, "live lock PID matches")
    assert_eq(info_live.safe_to_cleanup, false, "live lock sets safe_to_cleanup=false")

    -- R4-F2: Three-state H.probe_pid_alive distinguishes alive, confirmed ESRCH exited, EPERM, and kill -0 exec failure
    do
      local orig_exec_f2 = rex.exec
      local kill_mode = "alive"
      local restore_kill_exec = H.stub(rex, "exec", setmetatable({ start = orig_exec_f2.start }, {
        __call = function(_, argv, opts)
          if type(argv) == "table" and argv[1] == "env" and argv[3] == "kill" and argv[4] == "-0" then
            if kill_mode == "alive" then
              return { ok = true, code = 0, stdout = "", stderr = "" }
            elseif kill_mode == "esrch" then
              return { ok = false, code = 1, stdout = "", stderr = "kill: 999999: No such process\n" }
            elseif kill_mode == "eperm" then
              return { ok = false, code = 1, stdout = "", stderr = "kill: 1: Operation not permitted\n" }
            elseif kill_mode == "exec_fail" then
              return nil, "simulated kill -0 exec failure"
            end
          end
          return orig_exec_f2(argv, opts)
        end,
      }))

      kill_mode = "alive"
      assert_eq(H.probe_pid_alive(12345), "alive", "probe_pid_alive returns alive on exit 0")

      kill_mode = "esrch"
      assert_eq(H.probe_pid_alive(999999), "exited", "probe_pid_alive returns exited on ESRCH")

      kill_mode = "eperm"
      local st_ep, why_ep = H.probe_pid_alive(1)
      assert_eq(st_ep, "unverified", "probe_pid_alive returns unverified on EPERM (R4-F2)")
      assert_true(tostring(why_ep):find("EPERM", 1, true) ~= nil, "EPERM reason preserved")

      kill_mode = "exec_fail"
      local st_ef, why_ef = H.probe_pid_alive(12345)
      assert_eq(st_ef, "unverified", "probe_pid_alive returns unverified on kill -0 exec failure (R4-F2)")
      assert_true(tostring(why_ef):find("exec failed", 1, true) ~= nil, "exec failure reason preserved")

      -- Verify check_no_lingering_locks + stop_tracked_pids + cleanup_tmpdirs_if_safe under BOTH EPERM and exec_fail
      for _, mode_case in ipairs({ "eperm", "exec_fail" }) do
        kill_mode = mode_case
        local sub_u = H.new({ quiet = true })
        local u_root = sub_u.tmpdir("f2-unverified-" .. mode_case)
        local u_lock = util.join_path(u_root, "run-u", "daemon.lock")
        util.mkdir_p(util.dirname(u_lock))
        assert_true(util.write_json(u_lock, { pid = 42424 }), "write lock for " .. mode_case)

        local ok_ul, ul_list, ul_alive, ul_info = sub_u.check_no_lingering_locks(u_root)
        assert_eq(ok_ul, false, mode_case .. ": lock check fails when kill -0 is unverified")
        assert_eq(#ul_alive, 0, mode_case .. ": unverified lock not classified as confirmed alive")
        assert_eq(ul_info.safe_to_cleanup, false, mode_case .. ": safe_to_cleanup MUST be false (R4-F2)")
        assert_eq(#ul_info.unverified_locks, 1, mode_case .. ": recorded in unverified_locks")

        local sigs_u = {}
        local ok_stop_u, stop_u_errs = sub_u.stop_tracked_pids({
          { pid = 42424, label = "unver-" .. mode_case, fingerprint = { lstart = "Wed Dec 30 22:00:00 2026", command = "rex do main.lua" } },
        }, {
          kill_fn = function(sig, pid)
            sigs_u[#sigs_u + 1] = tostring(sig) .. ":" .. tostring(pid)
            return { ok = true }
          end,
          sleep_fn = function() end,
        })
        assert_eq(ok_stop_u, false, mode_case .. ": stop_tracked_pids fails when kill -0 is unverified (R4-F2)")
        assert_eq(#sigs_u, 0, mode_case .. ": ZERO signals sent when kill -0 is unverified (R4-F2)")
        assert_true(table.concat(stop_u_errs, "; "):find("unable to verify process liveness", 1, true) ~= nil, mode_case .. ": explains unverified liveness")

        local ca_calls_u = 0
        local orig_ca_u = sub_u.cleanup_all
        local restore_ca_u = H.stub(sub_u, "cleanup_all", function()
          ca_calls_u = ca_calls_u + 1
          return orig_ca_u()
        end)
        local ok_g_u, _, did_clean_u = sub_u.cleanup_tmpdirs_if_safe({
          root_dir = u_root,
          pids_ok = ok_stop_u,
          pid_errs = stop_u_errs,
          lock_info = ul_info,
          lock_list = ul_list,
          alive_lock_pids = ul_alive,
        })
        restore_ca_u()
        assert_eq(ok_g_u, false, mode_case .. ": cleanup_tmpdirs_if_safe refuses cleanup")
        assert_eq(did_clean_u, false, mode_case .. ": cleanup_all skipped")
        assert_eq(ca_calls_u, 0, mode_case .. ": cleanup_all NOT invoked (R4-F2)")
        assert_true(util.file_exists(util.join_path(u_root, H.MARKER_NAME)), mode_case .. ": tmpdir preserved on disk")
        assert_eq((sub_u.cleanup_all()), true, mode_case .. ": explicit teardown ok")
      end

      restore_kill_exec()
    end

    -- R3-F6: Corrupt / half-written daemon.lock MUST set safe_to_cleanup=false and block cleanup_all()
    local sub_corrupt = H.new({ quiet = true })
    local corrupt_root = sub_corrupt.tmpdir("corrupt-lock-root")
    local corrupt_lock = util.join_path(corrupt_root, "run-bad", "daemon.lock")
    util.mkdir_p(util.dirname(corrupt_lock))
    assert_true(util.write_file(corrupt_lock, '{"pid":'), "write half-written corrupt daemon.lock")
    local ok_corrupt, corrupt_list, corrupt_alive, info_corrupt = sub_corrupt.check_no_lingering_locks(corrupt_root)
    assert_eq(ok_corrupt, false, "corrupt daemon.lock reported as failure")
    assert_eq(#corrupt_alive, 0, "corrupt lock has 0 confirmed alive_pids")
    assert_eq(info_corrupt.safe_to_cleanup, false, "corrupt lock MUST set safe_to_cleanup=false (R3-F6)")
    assert_eq(#info_corrupt.unverified_locks, 1, "corrupt lock recorded in unverified_locks")
    local cleanup_all_called = 0
    local orig_sub_cleanup_all = sub_corrupt.cleanup_all
    local restore_ca1 = H.stub(sub_corrupt, "cleanup_all", function()
      cleanup_all_called = cleanup_all_called + 1
      return orig_sub_cleanup_all()
    end)
    local ok_guard_corrupt, guard_corrupt_errs, did_clean_corrupt = sub_corrupt.cleanup_tmpdirs_if_safe({
      root_dir = corrupt_root,
      lock_info = info_corrupt,
      lock_list = corrupt_list,
      alive_lock_pids = corrupt_alive,
    })
    restore_ca1()
    assert_eq(ok_guard_corrupt, false, "cleanup_tmpdirs_if_safe fails on corrupt lock")
    assert_eq(did_clean_corrupt, false, "cleanup_tmpdirs_if_safe does NOT run cleanup_all on corrupt lock")
    assert_eq(cleanup_all_called, 0, "cleanup_all was NOT invoked on corrupt lock (R3-F6)")
    assert_true(util.file_exists(util.join_path(corrupt_root, H.MARKER_NAME)), "corrupt_root preserved on disk")
    assert_true(table.concat(guard_corrupt_errs, "; "):find(corrupt_root, 1, true) ~= nil, "error reports preserved tmpdir path")
    assert_true(table.concat(guard_corrupt_errs, "; "):find(corrupt_lock, 1, true) ~= nil, "error reports corrupt lock path")

    -- Lock with invalid/missing numeric pid also blocks cleanup_all()
    assert_true(util.write_json(corrupt_lock, { pid = "not-a-number" }), "write non-numeric pid lock")
    local ok_badpid, badpid_list, badpid_alive, info_badpid = sub_corrupt.check_no_lingering_locks(corrupt_root)
    assert_eq(ok_badpid, false, "non-numeric pid lock fails")
    assert_eq(info_badpid.safe_to_cleanup, false, "non-numeric pid lock sets safe_to_cleanup=false")
    local ok_guard_badpid, _, did_clean_badpid = sub_corrupt.cleanup_tmpdirs_if_safe({
      root_dir = corrupt_root,
      lock_info = info_badpid,
      lock_list = badpid_list,
      alive_lock_pids = badpid_alive,
    })
    assert_eq(ok_guard_badpid, false, "cleanup_tmpdirs_if_safe fails on non-numeric pid lock")
    assert_eq(did_clean_badpid, false, "tmpdir preserved for non-numeric pid lock")
    assert_true(util.file_exists(util.join_path(corrupt_root, H.MARKER_NAME)), "corrupt_root still preserved")

    -- R3-F6: Lock scan failure (missing dir or find failure) MUST NOT trigger cleanup_all()
    local missing_scan_path = util.join_path(ldir, "no-such-dir")
    local ok_missing_lock, errs_missing_lock, alive_missing_lock, info_missing_lock = sub_corrupt.check_no_lingering_locks(missing_scan_path)
    assert_eq(ok_missing_lock, false, "lock scan failure on missing dir MUST return false (F6)")
    assert_eq(info_missing_lock.scan_ok, false, "missing dir scan_ok=false")
    assert_eq(info_missing_lock.safe_to_cleanup, false, "missing dir safe_to_cleanup=false (R3-F6)")
    assert_true(table.concat(errs_missing_lock, "; "):find("lock scan failed", 1, true) ~= nil, "lock scan error explicit")
    local scan_fail_ca_calls = 0
    local restore_ca2 = H.stub(sub_corrupt, "cleanup_all", function()
      scan_fail_ca_calls = scan_fail_ca_calls + 1
      return orig_sub_cleanup_all()
    end)
    local ok_guard_scan, guard_scan_errs, did_clean_scan = sub_corrupt.cleanup_tmpdirs_if_safe({
      root_dir = corrupt_root,
      lock_info = info_missing_lock,
      lock_list = errs_missing_lock,
      alive_lock_pids = alive_missing_lock,
    })
    restore_ca2()
    assert_eq(ok_guard_scan, false, "cleanup_tmpdirs_if_safe fails when lock scan fails")
    assert_eq(did_clean_scan, false, "cleanup_tmpdirs_if_safe does NOT run cleanup_all when lock scan fails (R3-F6)")
    assert_eq(scan_fail_ca_calls, 0, "cleanup_all NOT called on lock scan failure")
    assert_true(util.file_exists(util.join_path(corrupt_root, H.MARKER_NAME)), "tmpdir preserved on lock scan failure")
    assert_true(table.concat(guard_scan_errs, "; "):find("lock scan failed", 1, true) ~= nil, "scan failure reason preserved")

    -- Clean up corrupt_root explicitly now that all negative assertions passed
    assert_eq((sub_corrupt.cleanup_all()), true, "sub_corrupt explicit cleanup_all succeeds")

    local ok_empty_lock, errs_empty_lock, _, info_empty_lock = H.check_no_lingering_locks("")
    assert_eq(ok_empty_lock, false, "lock scan failure on empty path MUST return false (F6)")
    assert_eq(info_empty_lock.safe_to_cleanup, false, "empty root_dir safe_to_cleanup=false")
    assert_true(table.concat(errs_empty_lock, "; "):find("lock scan failed", 1, true) ~= nil, "empty root_dir error explicit")

    -- R2-F3 & R3-F2: track_pid identity fingerprint, untrack_pid, PID reuse protection, and unverified live PID refusal
    local pid_list = {}
    assert_eq((H.track_pid(pid_list, "not-a-pid", "bad")), false, "track_pid rejects non-numeric pid")
    assert_eq((H.track_pid(pid_list, -5, "neg")), false, "track_pid rejects negative pid")

    local sleeper1 = assert(rex.exec.start({ "sleep", "30" }))
    assert_true(H.track_pid(pid_list, sleeper1.pid, "test-sleeper-1"), "track_pid captures identity of real child")
    assert_eq(#pid_list, 1, "tracked pid count is 1")
    assert_true(type(pid_list[1].fingerprint) == "table" and pid_list[1].fingerprint.lstart ~= "", "captured process lstart fingerprint")
    assert_true(pid_list[1].fingerprint.command:find("sleep", 1, true) ~= nil, "captured process command fingerprint")
    assert_true(H.track_pid(pid_list, sleeper1.pid, "test-sleeper-1-dup"), "track_pid deduplicates pid")
    assert_eq(#pid_list, 1, "deduplicated pid list length is 1")
    local ok_stop_real, stop_real_errs = H.stop_tracked_pids(pid_list, { term_polls = 30, poll_interval = 0.05 })
    pcall(function() sleeper1:wait(2) end)
    assert_eq(ok_stop_real, true, "stop_tracked_pids cleanly stopped sleeper1: " .. table.concat(stop_real_errs, "; "))
    assert_eq(H.probe_pid_alive(sleeper1.pid), "exited", "sleeper1 verified exited via three-state probe")
    assert_eq(H.untrack_pid(pid_list, sleeper1.pid), true, "untrack_pid removes exited pid")
    assert_eq(#pid_list, 0, "pid_list empty after untrack_pid")
    assert_eq(H.untrack_pid(pid_list, sleeper1.pid), false, "untrack_pid returns false when already removed")

    -- R4-F2: Real child process with Chinese path argument in argv matches expect_cmd (no LC_ALL=C escaping mismatch)
    local cn_dir = util.join_path(ldir, "全自动测试")
    util.mkdir_p(cn_dir)
    local cn_sleeper = assert(rex.exec.start({
      "sh", "-c",
      'trap "kill $cpid 2>/dev/null; exit 0" TERM; sleep 30 & cpid=$!; wait $cpid',
      "wf-cn-test",
      cn_dir,
    }))
    local cn_list = {}
    local ok_cn_track, cn_track_err = H.track_pid(cn_list, cn_sleeper.pid, "cn-sleeper", { expect_cmd = cn_dir })
    assert_eq(ok_cn_track, true, "track_pid matches Chinese expect_cmd without locale escaping mismatch (R4-F2): " .. tostring(cn_track_err))
    assert_eq(#cn_list, 1, "cn_sleeper tracked")
    local ok_cn_stop, cn_stop_errs = H.stop_tracked_pids(cn_list, { term_polls = 30, poll_interval = 0.05 })
    pcall(function() cn_sleeper:wait(2) end)
    assert_eq(ok_cn_stop, true, "cn_sleeper stopped cleanly: " .. table.concat(cn_stop_errs, "; "))
    assert_eq(H.probe_pid_alive(cn_sleeper.pid), "exited", "cn_sleeper confirmed exited")

    -- R4-F2: Initial track_pid expect_cmd mismatch MUST record an unverified entry, send ZERO signals, and block cleanup_all()
    local sub_mismatch = H.new({ quiet = true })
    local mismatch_root = sub_mismatch.tmpdir("f2-expect-mismatch")
    local mismatch_list = {}
    local ok_mm, mm_err = sub_mismatch.track_pid(mismatch_list, 61099, "mismatch-daemon", {
      expect_cmd = "/tmp/expected-run-dir",
      probe_alive_fn = function() return "alive" end,
      ps_fn = function()
        return { lstart = "Wed Dec 30 22:00:00 2026", command = "/usr/bin/completely-different-process" }
      end,
    })
    assert_eq(ok_mm, false, "track_pid fails on initial expect_cmd mismatch (R4-F2)")
    assert_true(tostring(mm_err):find("did not match expected", 1, true) ~= nil, "mismatch error explains reason")
    assert_eq(#mismatch_list, 1, "failed track_pid STILL recorded unverified entry in list (R4-F2)")
    assert_true(mismatch_list[1].identity_error ~= nil, "unverified entry stores identity_error")

    local mm_signals = {}
    local ok_mm_stop, mm_stop_errs = sub_mismatch.stop_tracked_pids(mismatch_list, {
      probe_alive_fn = function() return "alive" end,
      kill_fn = function(sig, pid)
        mm_signals[#mm_signals + 1] = tostring(sig) .. ":" .. tostring(pid)
        return { ok = true }
      end,
      sleep_fn = function() end,
    })
    assert_eq(ok_mm_stop, false, "stop_tracked_pids fails on recorded expect_cmd mismatch entry (R4-F2)")
    assert_eq(#mm_signals, 0, "ZERO signals sent for expect_cmd mismatch entry (R4-F2)")
    local mm_ca_calls = 0
    local orig_mm_ca = sub_mismatch.cleanup_all
    local restore_mm_ca = H.stub(sub_mismatch, "cleanup_all", function()
      mm_ca_calls = mm_ca_calls + 1
      return orig_mm_ca()
    end)
    local ok_mm_guard, _, did_clean_mm = sub_mismatch.cleanup_tmpdirs_if_safe({
      root_dir = mismatch_root,
      pids_ok = ok_mm_stop,
      pid_errs = mm_stop_errs,
      lock_info = { safe_to_cleanup = true, reasons = {} },
    })
    restore_mm_ca()
    assert_eq(ok_mm_guard, false, "cleanup_tmpdirs_if_safe refuses cleanup after expect_cmd mismatch")
    assert_eq(did_clean_mm, false, "cleanup_all skipped after expect_cmd mismatch")
    assert_eq(mm_ca_calls, 0, "cleanup_all NOT invoked after expect_cmd mismatch (R4-F2)")
    assert_true(util.file_exists(util.join_path(mismatch_root, H.MARKER_NAME)), "mismatch_root preserved on disk")
    assert_eq((sub_mismatch.cleanup_all()), true, "sub_mismatch explicit cleanup ok")

    -- R3-F2: PID reuse stub test (different lstart OR same-second reuse with unrelated command) -> 0 signals sent!
    local reuse_list = {}
    local orig_fp = { lstart = "Wed Dec 30 22:00:00 2026", command = "rex do main.lua cmd=daemon run_dir=/tmp/wf-run-1" }
    assert_true(H.track_pid(reuse_list, 61001, "reused-diff-lstart", {
      fingerprint = orig_fp,
      expect_cmd = "/tmp/wf-run-1",
    }), "track stubbed pid 61001")
    assert_true(H.track_pid(reuse_list, 61002, "reused-same-sec", {
      fingerprint = orig_fp,
      expect_cmd = "/tmp/wf-run-1",
    }), "track stubbed pid 61002")

    local reuse_signals = {}
    local ok_reuse, reuse_errs = H.stop_tracked_pids(reuse_list, {
      is_alive_fn = function() return true end,
      ps_fn = function(pid)
        if pid == 61001 then
          return { lstart = "Wed Dec 30 22:05:12 2026", command = "/usr/bin/unrelated-user-app --serve" }
        elseif pid == 61002 then
          -- Even if PID was reused within the SAME second, different command is detected as reuse
          return { lstart = "Wed Dec 30 22:00:00 2026", command = "/usr/bin/other-tool" }
        end
        return nil
      end,
      kill_fn = function(sig, pid)
        reuse_signals[#reuse_signals + 1] = tostring(sig) .. ":" .. tostring(pid)
        return { ok = true }
      end,
      sleep_fn = function() end,
    })
    assert_eq(ok_reuse, true, "PID reuse skipped cleanly without error: " .. table.concat(reuse_errs, "; "))
    assert_eq(#reuse_signals, 0, "ZERO signals sent to reused PIDs (R3-F2)")

    -- R3-F2: `sh -c exec rex ...` command transition with matching lstart + expect_cmd IS recognized and stopped
    local exec_list = {}
    assert_true(H.track_pid(exec_list, 61003, "exec-transition", {
      fingerprint = { lstart = "Wed Dec 30 22:01:00 2026", command = "sh -c exec rex do main.lua run_dir=/tmp/wf-run-3" },
      expect_cmd = "/tmp/wf-run-3",
    }), "track exec-transition pid")
    local exec_alive = true
    local exec_signals = {}
    local ok_exec_stop, exec_stop_errs = H.stop_tracked_pids(exec_list, {
      is_alive_fn = function() return exec_alive end,
      ps_fn = function()
        return { lstart = "Wed Dec 30 22:01:00 2026", command = "/Users/x/.local/bin/rex do main.lua run_dir=/tmp/wf-run-3" }
      end,
      kill_fn = function(sig, pid)
        exec_signals[#exec_signals + 1] = tostring(sig) .. ":" .. tostring(pid)
        exec_alive = false
        return { ok = true }
      end,
      sleep_fn = function() end,
    })
    assert_eq(ok_exec_stop, true, "exec-transition daemon stopped cleanly: " .. table.concat(exec_stop_errs, "; "))
    assert_eq(#exec_signals, 1, "sent TERM to matching post-exec process")
    assert_eq(exec_signals[1], "TERM:61003", "exact TERM target")

    -- R3-F2: Live PID whose identity cannot be verified (ps fails OR missing fingerprint) MUST refuse to signal and error!
    local unverified_signals = {}
    local ok_unver_ps, unver_ps_errs = H.stop_tracked_pids({
      { pid = 61004, label = "ps-failed-live", fingerprint = orig_fp },
      { pid = 61005, label = "no-fingerprint-live" },
    }, {
      is_alive_fn = function() return true end,
      ps_fn = function() return nil, "ps permission denied" end,
      kill_fn = function(sig, pid)
        unverified_signals[#unverified_signals + 1] = tostring(sig) .. ":" .. tostring(pid)
        return { ok = true }
      end,
      sleep_fn = function() end,
    })
    assert_eq(ok_unver_ps, false, "unverified live PIDs MUST fail stop_tracked_pids (R3-F2)")
    assert_eq(#unverified_signals, 0, "ZERO signals sent when live PID identity cannot be verified (R3-F2)")
    assert_eq(#unver_ps_errs, 2, "both unverified live PIDs reported as errors")
    assert_true(table.concat(unver_ps_errs, "; "):find("refused to signal", 1, true) ~= nil, "refusal reason explicit")

    -- R2-F3: Stubbed unkillable process WITH matching identity escalates TERM -> KILL and prevents premature tmpdir deletion
    local signals_sent = {}
    local sub_h = H.new({ quiet = true })
    local guarded_dir = sub_h.tmpdir("keep-while-live")
    local stuck_fp = { lstart = "Wed Dec 30 22:02:00 2026", command = "rex do main.lua cmd=daemon" }
    local ok_stop_stuck, stuck_errs = sub_h.stop_tracked_pids({
      { pid = 77777, label = "stub-daemon", fingerprint = stuck_fp },
    }, {
      term_polls = 2,
      kill_polls = 2,
      poll_interval = 0,
      is_alive_fn = function() return true end,
      ps_fn = function() return stuck_fp end,
      kill_fn = function(sig, pid)
        signals_sent[#signals_sent + 1] = tostring(sig) .. ":" .. tostring(pid)
        return { ok = true }
      end,
      sleep_fn = function() end,
    })
    assert_eq(ok_stop_stuck, false, "unkillable tracked process fails stop_tracked_pids")
    assert_eq(signals_sent[1], "TERM:77777", "sent TERM first")
    assert_eq(signals_sent[2], "KILL:77777", "escalated to KILL")
    assert_true(table.concat(stuck_errs, "; "):find("77777", 1, true) ~= nil, "error identifies stuck PID")
    local ok_stuck_guard, _, did_clean_stuck = sub_h.cleanup_tmpdirs_if_safe({
      root_dir = guarded_dir,
      pids_ok = ok_stop_stuck,
      pid_errs = stuck_errs,
      lock_info = { safe_to_cleanup = true, reasons = {} },
    })
    assert_eq(ok_stuck_guard, false, "cleanup_tmpdirs_if_safe blocks when tracked process remained live")
    assert_eq(did_clean_stuck, false, "did not delete tmpdir while live process remains")
    assert_true(util.file_exists(util.join_path(guarded_dir, H.MARKER_NAME)), "tmpdir NOT deleted while live process remains")
    assert_eq((sub_h.cleanup_all()), true, "sub_h cleanup_all cleans guarded_dir once test finishes")

    H.cleanup_tmpdir(ldir)
  end)

  -- 9. board.watch multi-tick watchdog & OSC 777 desktop notification gating (R2-F3, R2-F5)
  test("board.watch: multi-tick watchdog skips parked runs and isolated config silences OSC 777 notifications", function()
    local cfg_iso, info = H.make_cfg()
    local repo_dir = H.make_repo_cfg(util.join_path(info.base_dir, "board-watch-repo"), cfg_iso)
    cfg_iso._repo_root = repo_dir

    local origin = H.git_repo(util.join_path(info.base_dir, "bw-origin"))
    local clone_dir = util.join_path(info.work_root, "bw-origin", "bw-work")
    local git = require("git")
    assert_true(git.clone_local(origin, clone_dir, "main", "aiw/bw-work") ~= nil, "clone for board.watch test")

    local function run_board_ticks(test_cfg, st_mutator, max_ticks, on_sleep)
      local rdir = state.run_dir(test_cfg, "bw-origin", "bw-work-" .. util.uuid():sub(1, 6))
      util.mkdir_p(rdir)
      local st = state.new_state{
        project = "bw-origin",
        work = "bw-work",
        origin_repo = origin,
        clone_dir = clone_dir,
        base_branch = "main",
        branch = "aiw/bw-work",
        docs_dir = "docs/bw-work",
      }
      st.cloned = true
      st.stage = "working"
      st_mutator(st)
      state.save(rdir, st)

      local out_chunks = {}
      local resurrect_calls = 0
      local sleep_count = 0
      H.stub(io, "write", function(...)
        for i = 1, select("#", ...) do out_chunks[#out_chunks + 1] = tostring(select(i, ...)) end
        return io.stdout
      end)
      H.stub(io, "flush", function() return true end)
      H.stub(rex, "sleep", function()
        sleep_count = sleep_count + 1
        if on_sleep then on_sleep(sleep_count, rdir, st) end
      end)
      H.stub(handoff, "ensure_daemon_alive", function()
        resurrect_calls = resurrect_calls + 1
        return { needed = true, started = false }
      end)

      local res, err = board.watch(test_cfg, rdir, { max_ticks = max_ticks, interval = 1 })
      H.restore_stubs()
      assert_true(res ~= nil and res.ok, "board.watch succeeded: " .. tostring(err))
      assert_eq(res.ticks, max_ticks, "board.watch ran exact tick count")
      return table.concat(out_chunks), resurrect_calls
    end

    -- R2-F3: Parked active run (like Test O's `other`) NEVER triggers ensure_daemon_alive across 6 ticks
    local out_parked, calls_parked = run_board_ticks(cfg_iso, function(st)
      st.stage = "working"
      st.freeze_dispatch = true
      state.set_waiting(st, "manual", "parked for board preservation test", { "unfreeze" })
    end, 6)
    assert_eq(calls_parked, 0, "parked waiting_human run triggers 0 daemon resurrections over 6 ticks (R2-F3)")
    -- R2-F5: Isolated config (board_desktop_notifications=false) emits ZERO OSC 777 notifications on waiting state
    assert_eq(out_parked:find("\27]777;notify;", 1, true) ~= nil, false,
      "isolated config emits NO OSC 777 notification in waiting_human state (R2-F5)")

    -- R2-F5: Isolated config emits ZERO OSC 777 notifications even on a real working -> done transition
    local out_done_iso = run_board_ticks(cfg_iso, function(st)
      st.stage = "working"
    end, 2, function(tick_idx, rdir, st)
      if tick_idx == 1 then
        st.stage = "done"
        state.save(rdir, st)
      end
    end)
    assert_eq(out_done_iso:find("\27]777;notify;", 1, true) ~= nil, false,
      "isolated config emits NO OSC 777 notification on working -> done transition (R2-F5)")

    -- R3-F3: Simulate Test O's exact approve-plan -> manual reconcile_once race window:
    -- board starts while run is in discuss/waiting, then after tick 2 approve-plan persists
    -- stage="dispatch" + waiting_human=false on disk before tick 3 runs!
    local _, calls_approve_iso = run_board_ticks(cfg_iso, function(st)
      st.stage = "discuss"
      st.cloned = false
      state.set_waiting(st, "plan", "awaiting approve-plan", { "approve" })
    end, 6, function(tick_idx, rdir, st)
      if tick_idx == 2 then
        st.stage = "dispatch"
        st.cloned = true
        state.clear_waiting(st)
        st.conductor_paused = false
        state.save(rdir, st)
      end
    end)
    assert_eq(calls_approve_iso, 0,
      "isolated config (board_auto_start_daemon=false) triggers 0 daemon starts even when tick 3 hits post-approve-plan dispatch window (R3-F3)")

    -- R2-F3 & R3-F3: Default production config (board_auto_start_daemon = nil) STILL resurrects daemon on tick 3 & tick 6
    local cfg_prod_default = util.deepcopy(cfg_iso)
    cfg_prod_default.settings.board_desktop_notifications = nil
    cfg_prod_default.settings.board_auto_start_daemon = nil

    local _, calls_approve_prod = run_board_ticks(cfg_prod_default, function(st)
      st.stage = "discuss"
      st.cloned = false
      state.set_waiting(st, "plan", "awaiting approve-plan", { "approve" })
    end, 6, function(tick_idx, rdir, st)
      if tick_idx == 2 then
        st.stage = "dispatch"
        st.cloned = true
        state.clear_waiting(st)
        st.conductor_paused = false
        state.save(rdir, st)
      end
    end)
    assert_eq(calls_approve_prod, 2,
      "default production config (board_auto_start_daemon=nil) still triggers watchdog on ticks 3 and 6 after approve-plan")

    local _, calls_active_prod = run_board_ticks(cfg_prod_default, function(st)
      st.stage = "working"
      st.waiting_human = false
      st.conductor_paused = false
    end, 6)
    assert_eq(calls_active_prod, 2, "unparked active run under default config triggers watchdog on ticks 3 and 6")

    -- R2-F5: Default production config (board_desktop_notifications = nil) preserves existing OSC 777 notifications
    local out_wait_prod = run_board_ticks(cfg_prod_default, function(st)
      st.stage = "working"
      state.set_waiting(st, "quota", "worker quota hit", { "retry" })
    end, 1)
    assert_true(out_wait_prod:find("\27]777;notify;", 1, true) ~= nil,
      "default config (board_desktop_notifications=nil) still emits OSC 777 in waiting state")

    local out_done_prod = run_board_ticks(cfg_prod_default, function(st)
      st.stage = "working"
    end, 2, function(tick_idx, rdir, st)
      if tick_idx == 1 then
        st.stage = "done"
        state.save(rdir, st)
      end
    end)
    assert_true(out_done_prod:find("\27]777;notify;", 1, true) ~= nil,
      "default config (board_desktop_notifications=nil) still emits OSC 777 on working -> done transition")

    H.cleanup_tmpdir(info.base_dir)
  end)
end
