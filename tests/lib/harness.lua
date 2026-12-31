-- Unified test harness for oh-my-aiworkflow v2 (Lua 5.1 / Rex 1.0.1 compatible).
--
-- ============================================================================
-- PUBLIC API (shared by tests/run_tests.lua, tests/unit/*.lua, and E2E suites)
-- ============================================================================
--
-- Unit test files under `tests/unit/*.lua` MUST return a registration function:
--
--   return function(H)
--     H.test("my feature works", function()
--       local tmp = H.tmpdir("my-feature")
--       local cfg, info = H.make_cfg(tmp)
--       H.stub(rex.exec, "start", function() return { pid = 999 } end)
--       H.assert_eq(cfg.settings.auto_open_board, false, "board disabled")
--       H.assert_error(function() error("boom") end, "boom")
--     end)
--   end
--
-- Core fields & functions on `H`:
--   H.REPO_ROOT                          Absolute path to repository root.
--   H.new(opts)                          Create an isolated harness runner instance
--                                        (opts: { only = <str>, quiet = <bool> }).
--   H.set_filter(keyword)                Set `only=<keyword>` case-insensitive substring filter.
--   H.get_filter()                       Get current filter string or nil.
--   H.test(name, fn)                     Run a test case (respects filter; auto-restores
--                                        all H.stub() overrides when fn exits or errors).
--   H.assert_eq(actual, expected, msg)   Fail unless actual == expected.
--   H.assert_true(val, msg)              Fail unless val is truthy.
--   H.assert_error(fn, pattern, msg)     Assert fn() raises an error; optional pattern
--                                        checked as plain substring (fallback Lua pattern).
--                                        Returns tostring(err).
--   H.stub(tbl, key, replacement)        Temporarily replace tbl[key] until the enclosing
--                                        H.test() ends (or until returned restore() is called).
--   H.restore_stubs()                    Immediately restore all active stubs (LIFO).
--   H.tmpdir(prefix, opts)               Create unique temp dir via `mktemp -d` with an
--                                        instance-scoped ownership marker. Returns `dir, cleanup_fn`.
--   H.cleanup_tmpdir(dir)                Remove a temp dir ONLY if it was tracked by this
--                                        instance and its marker matches this instance's owner_id.
--   H.cleanup_all()                      Clean up all tracked tmpdirs; existing dir with missing/
--                                        mismatched marker is refused and reported as an error.
--   H.git_repo(dir_or_opts, opts)        Init a git repo on branch `main` with initial commit.
--                                        Returns `dir, head_sha`.
--   H.make_fake_bin(dir, body, opts)     Install fake `claude`/`codex`/`agy` executables in dir
--                                        via staging temp file + atomic rename (refusing symlinks,
--                                        hardlinks nlink>1, and writes outside dir/base_dir/REPO_ROOT).
--   H.link_fake_bin(dir, script, opts)   Copy external script into dir atomically (never chmod/link/
--                                        write via symlinks, hardlinks nlink>1, or outside dir/base_dir)
--                                        and symlink tools inside dir.
--   H.make_tripwire_bin(dir, m, opts)    Install tripwire `claude`/`codex`/`agy` atomically (refusing
--                                        symlinks/hardlinks) that record marker and exit 99 if executed.
--   H.make_cfg(base_dir_or_opts, opts)   Build an isolated models config: work_root, cache_root,
--                                        fake_bin_dir, and EVERY profile `bin` are physically
--                                        verified inside `base_dir` (and executable); board,
--                                        watchdog auto-start, popups, notifications (incl. OSC 777),
--                                        auto-push-back, quota preflight and auto-fallback are ALL
--                                        off by default. Returns `cfg, info`.
--   H.make_repo_cfg(dir, cfg)            Materialize an isolated repo root at `dir` (strictly
--                                        outside REPO_ROOT and inside cfg._isolated_base_dir when
--                                        set, refusing symlinks & hardlinks at dir/config/models.toml)
--                                        with safe symlinks to bin/lua/roles/schemas and an atomically
--                                        written config/models.toml serialized from `cfg`, then reload
--                                        and verify roots, profile bins, and side-effect flags.
--                                        Returns `dir, loaded_cfg`.
--   H.sample_plan(opts)                  Schema-compliant plan matching schemas/plan.schema.json.
--   H.sample_review(opts)                Schema-compliant review (changes_requested with F1).
--   H.sample_review_pass(opts)           Schema-compliant review (pass, findings = {}).
--   H.sample_triage(opts)                Schema-compliant triage matching schemas/triage.schema.json.
--   H.load_unit_file(path)               Load & execute a single unit test file; load/syntax/
--                                        return-type errors are recorded as test failures.
--   H.load_unit_dir(dir)                 Discover & load sorted `*.lua` files in `dir` via NUL-
--                                        delimited `find -print0` (preserving exact filenames).
--   H.check_syntax(dirs)                 Run `loadfile` across all `*.lua` under `dirs`.
--   H.snapshot_sessions(rexc_mod, opts)  Snapshot pre-existing sessions + caller session_id before
--                                        creating any test session.
--   H.verify_owned_session(sid, snap, opts) Reject empty, caller-current, or pre-existing sessions.
--   H.track_session(list, sid, snap, opts) Verify ownership and register sid into list immediately.
--   H.reconcile_subprocess_sessions(list, snap_before, rexc_mod, opts)
--                                        Reconcile sessions after a subprocess call (even on save
--                                        failure / JSON parse failure / override recreating a session)
--                                        using parsed JSON, run_dir/state.json, unique workspace_label,
--                                        and post-call session.list diff; flags unverified states.
--   H.run_with_session_guard(list, rexc_mod, call_fn, opts)
--                                        Snapshot sessions before call_fn, execute call_fn safely,
--                                        and always run reconcile_subprocess_sessions before returning.
--   H.cleanup_sessions(sids, rexc_mod, opts) Destroy ONLY owned sessions via rexc.destroy_session
--                                        (refusing caller/pre-existing sessions as failure) and
--                                        verify none remain in session.list.
--   H.probe_pid_alive(pid)               Three-state PID liveness probe via `env LC_ALL=C kill -0`:
--                                        returns `"alive"`, `"exited"` (confirmed ESRCH), or
--                                        `"unverified", reason` (EPERM / exec failure / unknown).
--   H.track_pid(list, pid, label, opts)  Register a background PID started by this suite with
--                                        its process identity fingerprint (lstart + UTF-8 command);
--                                        records unverified error entry on failure to block cleanup.
--   H.untrack_pid(list, pid)             Remove a PID from tracking immediately after confirmed exit.
--   H.stop_tracked_pids(list, opts)      Verify process identity and three-state liveness before
--                                        signaling (TERM -> KILL); skip reused PIDs, refuse
--                                        unverified/EPERM/failed-registration PIDs as error.
--   H.check_no_lingering_locks(dir, opts) Verify no daemon.lock files remain; returns
--                                        `ok, details, alive_pids, info` where `info.safe_to_cleanup`
--                                        is true ONLY when scan succeeded and every lock had a
--                                        valid numeric PID confirmed exited (ESRCH).
--   H.cleanup_tmpdirs_if_safe(opts)      Run cleanup_all ONLY when session cleanup/verification
--                                        (sessions_ok), tracked PIDs (pids_ok), and lock scan
--                                        (lock_info.safe_to_cleanup) all confirm zero live/unverified
--                                        sessions or background daemons.
--   H.record_failure(name, err)          Record an explicit failure.
--   H.summary()                          Return `{ passed, failed, skipped, errors }`.

local script_path = debug.getinfo(1, "S").source
if script_path:sub(1, 1) == "@" then script_path = script_path:sub(2) end
local lib_dir = script_path:match("^(.*)/[^/]+$") or "."
local tests_dir = lib_dir:match("^(.*)/[^/]+$") or "."
local REPO_ROOT = tests_dir:match("^(.*)/[^/]+$") or tests_dir

local lua_glob = REPO_ROOT .. "/lua/?.lua"
if not package.path:find(lua_glob, 1, true) then
  package.path = lua_glob .. ";" .. package.path
end

local util = require("util")
local config = require("config")
local handoff = require("handoff")

local MARKER_NAME = ".wf-test-harness-owner"
local MARKER_MAGIC = "WF_TEST_HARNESS_OWNER=v1"
local instance_seq = 0

local DEFAULT_FAKE_AGENT = [[#!/bin/sh
set -u
tool=$(basename "$0")
out_file=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then out_file="$arg"; fi
  prev="$arg"
done
json='{"verdict":"pass","summary":"fake ok","test_coverage_ok":true,"findings":[]}'
[ -n "$out_file" ] && printf '%s\n' "$json" > "$out_file"
if [ "$tool" = "codex" ]; then
  echo '{"type":"thread.started","thread_id":"fake-codex-1"}'
  echo '{"type":"item.completed","item":{"type":"agent_message","text":"DONE"}}'
  echo '{"type":"turn.completed"}'
elif [ "$tool" = "claude" ]; then
  echo '{"type":"result","subtype":"success","is_error":false,"session_id":"fake-claude-1","result":"DONE"}'
else
  echo '{"event":"result","result":{"conversation_id":"fake-agy-1","status":"SUCCESS","response":"DONE"}}'
fi
exit 0
]]

local function toml_escape_string(s)
  return '"' .. tostring(s):gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\n", "\\n"):gsub("\r", "\\r"):gsub("\t", "\\t") .. '"'
end

local function toml_format_value(v)
  local tv = type(v)
  if tv == "boolean" then
    return v and "true" or "false"
  elseif tv == "number" then
    return tostring(v)
  elseif tv == "string" then
    return toml_escape_string(v)
  elseif tv == "table" then
    local parts = {}
    for _, item in ipairs(v) do
      parts[#parts + 1] = toml_format_value(item)
    end
    return "[" .. table.concat(parts, ", ") .. "]"
  end
  return toml_escape_string(tostring(v))
end

local function toml_format_key(k)
  local ks = tostring(k)
  if ks:match("^[%w_%-]+$") then
    return ks
  end
  return toml_escape_string(ks)
end

local function is_array_table(v, treat_empty_as_array)
  if type(v) ~= "table" then return false end
  local count = 0
  for k in pairs(v) do
    count = count + 1
    if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
      return false
    end
  end
  if count == 0 then
    return treat_empty_as_array == true
  end
  for i = 1, count do
    if v[i] == nil then return false end
  end
  return true
end

local function deep_equal(a, b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  for k, v in pairs(a) do
    if not deep_equal(v, b[k]) then return false end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
end

local function split_nul(raw)
  local out = {}
  if type(raw) ~= "string" or raw == "" then return out end
  local pos = 1
  local len = #raw
  while pos <= len do
    local z = raw:find("\0", pos, true)
    if z then
      local item = raw:sub(pos, z - 1)
      if item ~= "" then out[#out + 1] = item end
      pos = z + 1
    else
      local item = raw:sub(pos)
      if item ~= "" then out[#out + 1] = item end
      break
    end
  end
  return out
end

-- Serialize a parsed models config table directly to pure TOML subset compatible with lua/config.lua.
-- Avoids line-by-line regex patching so inline comments, quoted section names, and multiline arrays
-- in the source models.toml can never bypass isolation.
local function serialize_models_toml(cfg)
  local out = { "# Generated isolated models.toml by tests/lib/harness.lua" }

  local function emit_table(tbl, prefix, depth)
    local leaves = {}
    local subtables = {}
    local container_of_tables = (depth == 0) or (prefix == "profiles") or (prefix == "roles")
    for _, k in ipairs(util.keys(tbl)) do
      local ks = tostring(k)
      if not (depth == 0 and util.starts_with(ks, "_")) then
        local v = tbl[k]
        if type(v) == "table" and not is_array_table(v, not container_of_tables) then
          subtables[#subtables + 1] = k
        else
          leaves[#leaves + 1] = k
        end
      end
    end

    if prefix ~= "" and (#leaves > 0 or #subtables == 0) then
      out[#out + 1] = ""
      out[#out + 1] = "[" .. prefix .. "]"
      for _, k in ipairs(leaves) do
        out[#out + 1] = toml_format_key(k) .. " = " .. toml_format_value(tbl[k])
      end
    elseif prefix == "" then
      for _, k in ipairs(leaves) do
        out[#out + 1] = toml_format_key(k) .. " = " .. toml_format_value(tbl[k])
      end
    end

    for _, k in ipairs(subtables) do
      local child_prefix = (prefix == "") and toml_format_key(k) or (prefix .. "." .. toml_format_key(k))
      emit_table(tbl[k], child_prefix, depth + 1)
    end
  end

  emit_table(cfg, "", 0)
  return table.concat(out, "\n") .. "\n"
end

local function new_harness(opts)
  opts = opts or {}
  local H = {}
  H.REPO_ROOT = REPO_ROOT
  H.MARKER_NAME = MARKER_NAME
  H.MARKER_MAGIC = MARKER_MAGIC

  local passed = 0
  local failed = 0
  local skipped = 0
  local errors = {}
  local filter = (type(opts.only) == "string" and util.trim(opts.only) ~= "") and util.trim(opts.only) or nil
  local quiet = opts.quiet == true
  instance_seq = instance_seq + 1
  local owner_id = util.uuid() .. "-" .. tostring(instance_seq)
  local tracked_tmpdirs = {}
  local stub_stack = {}

  local function log_line(s)
    if not quiet then print(s) end
  end

  function H.set_filter(keyword)
    if type(keyword) == "string" and util.trim(keyword) ~= "" then
      filter = util.trim(keyword)
    else
      filter = nil
    end
  end

  function H.get_filter()
    return filter
  end

  function H.assert_eq(actual, expected, msg)
    if actual ~= expected then
      error(string.format("%s: expected %s, got %s", msg or "assert_eq", tostring(expected), tostring(actual)), 2)
    end
  end

  function H.assert_true(val, msg)
    if not val then
      error(msg or "expected truthy value", 2)
    end
  end

  function H.assert_error(fn, pattern, msg)
    if type(fn) ~= "function" then
      error("assert_error expects a function", 2)
    end
    local ok, err = pcall(fn)
    if ok then
      error((msg or "assert_error") .. ": expected error, but succeeded", 2)
    end
    local err_str = tostring(err)
    if type(pattern) == "string" and pattern ~= "" then
      local matched = err_str:find(pattern, 1, true) ~= nil
      if not matched then
        local ok_p, res_p = pcall(string.find, err_str, pattern)
        matched = (ok_p and res_p ~= nil)
      end
      if not matched then
        error(string.format("%s: error %q did not match %q", msg or "assert_error", err_str, pattern), 2)
      end
    end
    return err_str
  end

  function H.stub(tbl, key, replacement)
    if type(tbl) ~= "table" then
      error("H.stub expects a table as first argument", 2)
    end
    local entry = {
      tbl = tbl,
      key = key,
      orig = rawget(tbl, key),
      restored = false,
    }
    stub_stack[#stub_stack + 1] = entry
    tbl[key] = replacement
    return function()
      if not entry.restored then
        entry.restored = true
        entry.tbl[entry.key] = entry.orig
      end
    end
  end

  function H.restore_stubs(down_to)
    local stop = down_to or 0
    while #stub_stack > stop do
      local entry = table.remove(stub_stack)
      if entry and not entry.restored then
        entry.restored = true
        entry.tbl[entry.key] = entry.orig
      end
    end
  end

  function H.record_failure(name, err)
    failed = failed + 1
    local text = tostring(name) .. ": " .. tostring(err)
    errors[#errors + 1] = text
    log_line("FAIL  " .. tostring(name) .. " -> " .. tostring(err))
  end

  function H.test(name, fn)
    if filter then
      if not tostring(name):lower():find(filter:lower(), 1, true) then
        skipped = skipped + 1
        return false
      end
    end
    local stub_mark = #stub_stack
    local ok, err = pcall(fn)
    H.restore_stubs(stub_mark)
    if ok then
      passed = passed + 1
      log_line("PASS  " .. tostring(name))
      return true
    else
      H.record_failure(name, err)
      return false
    end
  end

  function H.tmpdir(prefix, t_opts)
    t_opts = t_opts or {}
    local safe = tostring(prefix or "wf-test"):gsub("[^%w_%-]", "-")
    if safe == "" then safe = "wf-test" end
    local base_tmp = t_opts.parent or os.getenv("TMPDIR") or "/tmp"
    base_tmp = base_tmp:gsub("/+$", "")
    if base_tmp == "" then base_tmp = "/tmp" end
    util.mkdir_p(base_tmp)
    local template = base_tmp .. "/" .. safe .. ".XXXXXXXXXX"
    local r, err = rex.exec({ "mktemp", "-d", template })
    if not r or not r.ok then
      error("mktemp -d failed for " .. template .. ": " .. tostring(err or (r and r.stderr)), 2)
    end
    local dir = util.trim(r.stdout)
    if dir == "" then
      error("mktemp -d returned empty path", 2)
    end
    local marker_path = util.join_path(dir, MARKER_NAME)
    local marker_body = table.concat({
      MARKER_MAGIC,
      "owner_id=" .. owner_id,
      "prefix=" .. safe,
      "created_at=" .. util.now_iso(),
    }, "\n") .. "\n"
    local wok, werr = util.write_file(marker_path, marker_body)
    if not wok then
      error("failed to write tmpdir ownership marker: " .. tostring(werr), 2)
    end
    local norm_dir = util.normalize_path(dir)
    tracked_tmpdirs[norm_dir] = true
    local function cleanup_fn()
      return H.cleanup_tmpdir(dir)
    end
    return dir, cleanup_fn
  end

  function H.has_tmpdir_marker(dir)
    if type(dir) ~= "string" or util.trim(dir) == "" then return false end
    local norm = util.normalize_path(dir)
    if norm == "" or norm == "/" then return false end
    local marker_path = util.join_path(norm, MARKER_NAME)
    local content = util.read_file(marker_path)
    if type(content) ~= "string" then return false end
    local lines = util.split_lines(content)
    if lines[1] ~= MARKER_MAGIC then return false end
    local marker_owner = nil
    for i = 2, #lines do
      local v = lines[i]:match("^owner_id=(.+)$")
      if v then
        marker_owner = util.trim(v)
        break
      end
    end
    return marker_owner == owner_id
  end

  function H.cleanup_tmpdir(dir)
    if type(dir) ~= "string" or util.trim(dir) == "" then
      return false, "refused to remove empty path"
    end
    local norm = util.normalize_path(dir)
    if norm == "" or norm == "/" then
      return false, "refused to remove root path: " .. tostring(dir)
    end
    local home = util.normalize_path(os.getenv("HOME") or "")
    if home ~= "" and norm == home then
      return false, "refused to remove HOME directory"
    end
    if not tracked_tmpdirs[norm] then
      return false, "refused to remove untracked directory (not owned by this harness instance): " .. tostring(dir)
    end
    if not H.has_tmpdir_marker(norm) then
      return false, "refused to remove directory without matching harness ownership marker: " .. tostring(dir)
    end
    local r, err = rex.exec({ "rm", "-rf", norm })
    if not r or not r.ok then
      return false, "rm -rf failed: " .. tostring(err or (r and r.stderr))
    end
    tracked_tmpdirs[dir] = nil
    tracked_tmpdirs[norm] = nil
    return true
  end

  function H.cleanup_all()
    local errs = {}
    local dirs = {}
    for d in pairs(tracked_tmpdirs) do
      dirs[#dirs + 1] = d
    end
    table.sort(dirs)
    for _, d in ipairs(dirs) do
      local exists_r, ex_err = rex.exec({ "sh", "-c", '[ -e "$1" ] || [ -L "$1" ]', "wf-test-exists", d })
      if not exists_r then
        errs[#errs + 1] = tostring(d) .. ": existence check failed: " .. tostring(ex_err)
      elseif exists_r.ok then
        local ok, err = H.cleanup_tmpdir(d)
        if not ok then
          errs[#errs + 1] = tostring(d) .. ": " .. tostring(err)
        end
      else
        tracked_tmpdirs[d] = nil
      end
    end
    return #errs == 0, errs
  end

  function H.git_repo(dir_or_opts, g_opts)
    local dir, opts_t
    if type(dir_or_opts) == "table" then
      opts_t = dir_or_opts
      dir = opts_t.dir
    else
      dir = dir_or_opts
      opts_t = g_opts or {}
    end
    if not dir or dir == "" then
      dir = H.tmpdir(opts_t.prefix or "wf-git-repo")
    else
      util.mkdir_p(dir)
    end
    local branch = opts_t.branch or "main"
    local init_r = rex.exec({
      "sh", "-c",
      'git init -b "$1" && git config user.name wf && git config user.email wf@local',
      "wf-git-init",
      branch,
    }, { cwd = dir })
    H.assert_true(init_r and init_r.ok, "git init failed: " .. tostring(init_r and init_r.stderr))

    if type(opts_t.files) == "table" then
      for rel, content in pairs(opts_t.files) do
        local full = util.join_path(dir, rel)
        util.mkdir_p(util.dirname(full))
        H.assert_true(util.write_file(full, tostring(content)), "write repo file: " .. rel)
      end
    elseif type(opts_t.init_cmd) == "string" and opts_t.init_cmd ~= "" then
      local cr = rex.exec({ "sh", "-c", opts_t.init_cmd }, { cwd = dir })
      H.assert_true(cr and cr.ok, "repo init_cmd failed: " .. tostring(cr and cr.stderr))
    else
      H.assert_true(util.write_file(util.join_path(dir, "README.md"), "base\n"), "write README.md")
    end

    local commit_r = rex.exec({
      "sh", "-c",
      'git add -A && git commit -m "$1" && git rev-parse HEAD',
      "wf-git-commit",
      opts_t.commit_msg or "init",
    }, { cwd = dir })
    H.assert_true(commit_r and commit_r.ok, "git commit failed: " .. tostring(commit_r and commit_r.stderr))
    local lines = util.split_lines(util.trim(commit_r.stdout))
    local sha = util.trim(lines[#lines] or "")
    return dir, sha
  end

  local function assert_path_in_base(label, path, real_base, allow_equal)
    H.assert_true(type(path) == "string" and util.trim(path) ~= "", "isolated " .. tostring(label) .. " must be a non-empty path")
    local real_p, rerr = handoff.resolve_real_path(path)
    H.assert_true(real_p ~= nil, "failed to resolve isolated " .. tostring(label) .. " (" .. tostring(path) .. "): " .. tostring(rerr))
    local inside = util.starts_with(real_p, real_base .. "/") or (allow_equal == true and real_p == real_base)
    H.assert_true(
      inside,
      "isolated " .. tostring(label) .. " escaped base_dir (" .. tostring(real_base) .. "): " .. tostring(path) .. " -> " .. tostring(real_p)
    )
    return real_p
  end

  local function assert_not_in_repo_root(label, real_path)
    local real_repo = assert(handoff.resolve_real_path(REPO_ROOT))
    H.assert_true(
      real_path ~= real_repo and not util.starts_with(real_path, real_repo .. "/"),
      "refused to write inside REPO_ROOT (" .. tostring(real_repo) .. ") for " .. tostring(label) .. ": " .. tostring(real_path)
    )
  end

  local function assert_not_symlink(path, label, check_opts)
    check_opts = check_opts or {}
    local mode = check_opts.reject_dir and "no_dir" or (check_opts.reject_non_dir and "dir_only" or "any")
    local reject_hl = (check_opts.reject_hardlink == true) and "1" or "0"
    local r, err = rex.exec({
      "sh", "-c",
      table.concat({
        'p="$1"; mode="$2"; reject_hl="$3"',
        'if [ -L "$p" ]; then printf "refused symlink at %s\\n" "$p" >&2; exit 21; fi',
        'if [ "$mode" = "no_dir" ] && [ -d "$p" ]; then printf "refused directory at %s\\n" "$p" >&2; exit 22; fi',
        'if [ "$mode" = "dir_only" ] && [ -e "$p" ] && [ ! -d "$p" ]; then printf "refused non-directory at %s\\n" "$p" >&2; exit 23; fi',
        'if [ "$mode" = "no_dir" ] && [ -e "$p" ] && [ ! -f "$p" ]; then printf "refused non-regular file at %s\\n" "$p" >&2; exit 26; fi',
        'if [ "$reject_hl" = "1" ] && [ -f "$p" ]; then',
        '  nlink=$(stat -c "%h" "$p" 2>/dev/null || stat -f "%l" "$p" 2>/dev/null || true)',
        '  case "$nlink" in',
        '    ""|*[!0-9]*) printf "refused file with unverifiable hardlink count at %s\\n" "$p" >&2; exit 24 ;;',
        '  esac',
        '  if [ "$nlink" -gt 1 ]; then',
        '    printf "refused hardlink (nlink=%s) at %s\\n" "$nlink" "$p" >&2',
        '    exit 25',
        '  fi',
        'fi',
        'exit 0',
      }, "\n"),
      "wf-safe-path-check",
      path,
      mode,
      reject_hl,
    })
    H.assert_true(
      r and r.ok,
      "unsafe target for " .. tostring(label or path) .. ": " .. tostring(err or (r and util.trim(r.stderr)) or "path check failed")
    )
  end

  local function assert_safe_write_file_target(file_path, real_dir, real_base, label)
    H.assert_true(type(file_path) == "string" and util.trim(file_path) ~= "", tostring(label) .. " must be a non-empty path")
    local parent_dir = util.dirname(file_path)
    assert_not_symlink(parent_dir, tostring(label) .. " parent dir", { reject_non_dir = true })
    assert_not_symlink(file_path, label, { reject_dir = true, reject_hardlink = true })
    local real_parent = assert_path_in_base(tostring(label) .. " parent dir", parent_dir, real_dir, true)
    assert_not_in_repo_root(tostring(label) .. " parent dir", real_parent)
    local real_file = assert_path_in_base(label, file_path, real_dir, false)
    assert_not_in_repo_root(label, real_file)
    if real_base then
      assert_path_in_base(tostring(label) .. " parent dir", parent_dir, real_base, true)
      assert_path_in_base(label, file_path, real_base, false)
    end
    return real_file
  end

  local function safe_atomic_write_file(file_path, content, real_dir, real_base, label, w_opts)
    w_opts = w_opts or {}
    assert_safe_write_file_target(file_path, real_dir, real_base, label)
    local parent_dir = util.dirname(file_path)
    util.mkdir_p(parent_dir)
    assert_safe_write_file_target(file_path, real_dir, real_base, label)

    local mk_r, mk_err = rex.exec({ "mktemp", util.join_path(parent_dir, ".wf-atomic.XXXXXXXXXX") })
    local tmp_file = (mk_r and mk_r.ok and type(mk_r.stdout) == "string") and mk_r.stdout:gsub("[\r\n]+$", "") or ""
    H.assert_true(
      tmp_file ~= "",
      "mktemp failed for " .. tostring(label) .. ": " .. tostring(mk_err or (mk_r and util.trim(mk_r.stderr)))
    )
    local ok_step, step_err = pcall(function()
      assert_safe_write_file_target(tmp_file, real_dir, real_base, tostring(label) .. " staging temp file")
      local wok, werr = util.write_file(tmp_file, content)
      H.assert_true(wok, "failed to write " .. tostring(label) .. ": " .. tostring(werr))
      local mode = (w_opts.executable == true) and "0755" or "0644"
      local cm, cerr = rex.exec({ "chmod", mode, tmp_file })
      H.assert_true(cm and cm.ok, "chmod " .. mode .. " failed for " .. tostring(label) .. ": " .. tostring(cerr or (cm and util.trim(cm.stderr))))
      assert_safe_write_file_target(file_path, real_dir, real_base, label)
      local rok, rerr = os.rename(tmp_file, file_path)
      H.assert_true(rok, "atomic rename failed for " .. tostring(label) .. ": " .. tostring(rerr))
    end)
    if not ok_step then
      pcall(os.remove, tmp_file)
      error(step_err, 0)
    end
    return file_path
  end

  local function validate_fake_bin_dir(dir, f_opts)
    H.assert_true(type(dir) == "string" and util.trim(dir) ~= "", "fake bin dir must be non-empty")
    assert_not_symlink(dir, "fake bin dir", { reject_non_dir = true })
    local real_dir, derr = handoff.resolve_real_path(dir)
    H.assert_true(real_dir ~= nil and real_dir ~= "/", "failed to resolve fake bin dir (" .. tostring(dir) .. "): " .. tostring(derr))
    assert_not_in_repo_root("fake bin dir", real_dir)
    local real_base = nil
    if type(f_opts) == "table" and type(f_opts.base_dir) == "string" and f_opts.base_dir ~= "" then
      local rb, rberr = handoff.resolve_real_path(f_opts.base_dir)
      H.assert_true(rb ~= nil and rb ~= "/", "failed to resolve isolated base_dir (" .. tostring(f_opts.base_dir) .. "): " .. tostring(rberr))
      real_base = rb
      assert_path_in_base("fake_bin_dir", dir, real_base)
    end
    return real_dir, real_base
  end

  local function is_executable_file(path)
    local r = rex.exec({ "sh", "-c", '[ -f "$1" ] && [ -x "$1" ]', "wf-bin-check", path })
    return r ~= nil and r.ok == true
  end

  local function ensure_safe_symlink(src, dst, label)
    local r, err = rex.exec({
      "sh", "-c",
      table.concat({
        'src="$1"; dst="$2"',
        'if [ -L "$dst" ]; then',
        '  cur=$(readlink "$dst") || exit 11',
        '  if [ "$cur" = "$src" ]; then exit 0; fi',
        '  rm -f "$dst" || exit 12',
        '  ln -s "$src" "$dst" || exit 13',
        '  exit 0',
        'fi',
        'if [ -e "$dst" ]; then',
        '  printf "refused to overwrite non-symlink path: %s\\n" "$dst" >&2',
        '  exit 14',
        'fi',
        'ln -s "$src" "$dst" || exit 15',
      }, "\n"),
      "wf-safe-symlink",
      src,
      dst,
    })
    H.assert_true(
      r and r.ok,
      "safe symlink failed for " .. tostring(label or dst) .. ": " .. tostring(err or (r and util.trim(r.stderr)) or "unknown error")
    )
  end

  function H.link_fake_bin(dir, target_script, l_opts)
    local real_dir, real_base = validate_fake_bin_dir(dir, l_opts)
    H.assert_true(type(target_script) == "string" and target_script ~= "", "link_fake_bin requires target_script")
    local real_target = handoff.resolve_real_path(target_script)
    local local_script = target_script
    local needs_copy = (not real_target) or (not util.starts_with(real_target, real_dir .. "/"))
    if needs_copy then
      -- Never chmod or symlink directly to a script outside this temp bin dir; atomically copy into dir first.
      local copy_name = util.basename(target_script)
      if copy_name == "" or copy_name == "claude" or copy_name == "codex" or copy_name == "agy" then
        copy_name = "agent.sh"
      end
      local_script = util.join_path(dir, copy_name)
      assert_safe_write_file_target(local_script, real_dir, real_base, "copied fake script")
      local body, rerr = util.read_file(target_script)
      H.assert_true(body ~= nil, "failed to read fake target script " .. tostring(target_script) .. ": " .. tostring(rerr))
      safe_atomic_write_file(local_script, body, real_dir, real_base, "copied fake script", { executable = true })
    else
      assert_safe_write_file_target(local_script, real_dir, real_base, "local fake script")
      local body, rerr = util.read_file(local_script)
      H.assert_true(body ~= nil, "failed to read local fake script " .. tostring(local_script) .. ": " .. tostring(rerr))
      if not is_executable_file(local_script) then
        safe_atomic_write_file(local_script, body, real_dir, real_base, "local fake script", { executable = true })
      end
    end
    -- Re-verify target is not a symlink/hardlink and stays within real_dir before symlinking tool names
    assert_safe_write_file_target(local_script, real_dir, real_base, "verified fake script")
    for _, name in ipairs({ "claude", "codex", "agy" }) do
      ensure_safe_symlink(local_script, util.join_path(dir, name), "fake bin " .. name)
    end
    return dir
  end

  function H.make_fake_bin(dir, script_body, m_opts)
    local real_dir, real_base = validate_fake_bin_dir(dir, m_opts)
    local sh_path = util.join_path(dir, "agent.sh")
    safe_atomic_write_file(sh_path, script_body or DEFAULT_FAKE_AGENT, real_dir, real_base, "fake agent script", { executable = true })
    return H.link_fake_bin(dir, sh_path, m_opts)
  end

  function H.make_tripwire_bin(dir, marker_path, m_opts)
    local real_dir, real_base = validate_fake_bin_dir(dir, m_opts)
    local sh_path = util.join_path(dir, "tripwire.sh")
    local body = string.format(
      '#!/bin/sh\nprintf "TRIPWIRE tool=%%s args=%%s\\n" "$(basename "$0")" "$*" >> %s\necho "TRIPWIRE: real CLI invocation blocked" >&2\nexit 99\n',
      util.shell_quote(marker_path)
    )
    safe_atomic_write_file(sh_path, body, real_dir, real_base, "tripwire script", { executable = true })
    return H.link_fake_bin(dir, sh_path, m_opts)
  end

  function H.make_cfg(base_dir_or_opts, c_opts)
    local base_dir, opts_t
    if type(base_dir_or_opts) == "table" then
      opts_t = base_dir_or_opts
      base_dir = opts_t.base_dir
    else
      base_dir = base_dir_or_opts
      opts_t = c_opts or {}
    end
    if not base_dir or base_dir == "" then
      base_dir = H.tmpdir(opts_t.prefix or "wf-cfg")
    else
      util.mkdir_p(base_dir)
    end
    local real_base, rberr = handoff.resolve_real_path(base_dir)
    H.assert_true(real_base ~= nil and real_base ~= "/", "make_cfg failed to resolve base_dir (" .. tostring(base_dir) .. "): " .. tostring(rberr))

    local tag = opts_t.tag and ("-" .. tostring(opts_t.tag):gsub("[^%w_%-]", "-")) or ""
    local work_root = opts_t.work_root or util.join_path(base_dir, "work" .. tag)
    local cache_root = opts_t.cache_root or util.join_path(base_dir, "cache" .. tag)
    local fake_bin_dir = opts_t.fake_bin_dir or util.join_path(base_dir, "fakebin" .. tag)
    local overrides = opts_t.settings or opts_t.overrides

    -- Validate ALL target paths strictly inside base_dir BEFORE creating any directory or writing any file.
    assert_path_in_base("work_root", work_root, real_base)
    assert_path_in_base("cache_root", cache_root, real_base)
    assert_path_in_base("fake_bin_dir", fake_bin_dir, real_base)
    if type(overrides) == "table" then
      if overrides.work_root ~= nil then
        assert_path_in_base("overrides.work_root", overrides.work_root, real_base)
      end
      if overrides.cache_root ~= nil then
        assert_path_in_base("overrides.cache_root", overrides.cache_root, real_base)
      end
      if type(overrides.scan_roots) == "table" then
        for idx, sr in ipairs(overrides.scan_roots) do
          assert_path_in_base("overrides.scan_roots[" .. tostring(idx) .. "]", sr, real_base, true)
        end
      end
    end

    util.mkdir_p(work_root)
    util.mkdir_p(cache_root)
    if opts_t.fake_bin_dir then
      util.mkdir_p(fake_bin_dir)
    elseif opts_t.fake_target_script then
      H.link_fake_bin(fake_bin_dir, opts_t.fake_target_script, { base_dir = base_dir })
    else
      H.make_fake_bin(fake_bin_dir, opts_t.fake_script, { base_dir = base_dir })
    end

    local source_root = opts_t.source_repo_root or REPO_ROOT
    local cfg, cerr = config.load_models(source_root)
    H.assert_true(cfg ~= nil, "load_models failed: " .. tostring(cerr))
    cfg.settings.work_root = work_root
    cfg.settings.cache_root = cache_root
    cfg.settings.scan_roots = { base_dir }
    -- Disable all UI / board / watchdog / popup / notification / auto-push / external preflight side effects by default
    cfg.settings.check_agy_usage = false
    cfg.settings.auto_fallback_on_quota = false
    cfg.settings.auto_fallback_conductor_quota = false
    cfg.settings.auto_push_back_on_complete = false
    cfg.settings.auto_prompt_on_complete = false
    cfg.settings.auto_open_board = false
    cfg.settings.notify_conductor_on_gate = false
    cfg.settings.board_desktop_notifications = false
    cfg.settings.board_auto_start_daemon = false
    cfg.settings.auto_close_finished_workers = false
    cfg.settings.force_auto_push_back = false
    cfg.settings.force_notify_conductor = false
    cfg.settings.session_mode = "current"

    if type(overrides) == "table" then
      for k, v in pairs(overrides) do
        cfg.settings[k] = v
      end
    end

    -- Re-verify final effective settings roots after applying overrides
    assert_path_in_base("work_root", cfg.settings.work_root, real_base)
    assert_path_in_base("cache_root", cfg.settings.cache_root, real_base)
    assert_path_in_base("fake_bin_dir", fake_bin_dir, real_base)
    if type(cfg.settings.scan_roots) == "table" then
      for idx, sr in ipairs(cfg.settings.scan_roots) do
        assert_path_in_base("scan_roots[" .. tostring(idx) .. "]", sr, real_base, true)
      end
    end
    util.mkdir_p(cfg.settings.work_root)
    util.mkdir_p(cfg.settings.cache_root)

    H.assert_true(type(cfg.profiles) == "table", "make_cfg loaded config missing profiles")
    for pname, p in pairs(cfg.profiles) do
      H.assert_true(type(p.tool) == "string" and p.tool:match("^[%w_%-]+$") ~= nil, "invalid profile tool for " .. tostring(pname) .. ": " .. tostring(p.tool))
      p.bin = util.join_path(fake_bin_dir, p.tool)
      assert_path_in_base("profile." .. tostring(pname) .. ".bin", p.bin, real_base)
      H.assert_true(
        is_executable_file(p.bin),
        "isolated profile bin is missing or not executable for " .. tostring(pname) .. ": " .. tostring(p.bin)
      )
    end
    cfg._isolated_base_dir = base_dir

    local info = {
      base_dir = base_dir,
      work_root = cfg.settings.work_root,
      cache_root = cfg.settings.cache_root,
      fake_bin_dir = fake_bin_dir,
    }
    return cfg, info
  end

  function H.make_repo_cfg(dir, cfg)
    H.assert_true(type(dir) == "string" and dir ~= "", "make_repo_cfg requires target dir")
    H.assert_true(type(cfg) == "table", "make_repo_cfg requires cfg table")
    assert_not_symlink(dir, "make_repo_cfg target dir", { reject_non_dir = true })
    local real_dir, rderr = handoff.resolve_real_path(dir)
    H.assert_true(real_dir ~= nil and real_dir ~= "/", "make_repo_cfg failed to resolve target dir: " .. tostring(rderr))
    assert_not_in_repo_root("make_repo_cfg target dir", real_dir)

    local iso_base = cfg._isolated_base_dir
    local real_iso_base = nil
    if type(iso_base) == "string" and iso_base ~= "" then
      local rb, rberr = handoff.resolve_real_path(iso_base)
      H.assert_true(rb ~= nil and rb ~= "/", "make_repo_cfg failed to resolve isolated base_dir: " .. tostring(rberr))
      real_iso_base = rb
      assert_path_in_base("make_repo_cfg target dir", dir, real_iso_base)
    end

    local config_dir = util.join_path(dir, "config")
    local models_path = util.join_path(config_dir, "models.toml")
    assert_not_symlink(config_dir, "make_repo_cfg config dir", { reject_non_dir = true })
    local real_config_dir = assert_path_in_base("make_repo_cfg config dir", config_dir, real_dir)
    assert_not_in_repo_root("make_repo_cfg config dir", real_config_dir)
    if real_iso_base then
      assert_path_in_base("make_repo_cfg config dir", config_dir, real_iso_base)
    end
    assert_safe_write_file_target(models_path, real_dir, real_iso_base, "make_repo_cfg models.toml")

    util.mkdir_p(config_dir)
    for _, sub in ipairs({ "bin", "lua", "roles", "schemas" }) do
      ensure_safe_symlink(util.join_path(REPO_ROOT, sub), util.join_path(dir, sub), "make_repo_cfg:" .. sub)
    end
    local isolated_toml = serialize_models_toml(cfg)
    safe_atomic_write_file(models_path, isolated_toml, real_dir, real_iso_base, "make_repo_cfg models.toml", { executable = false })
    local loaded, lerr = config.load_models(dir)
    H.assert_true(loaded ~= nil, "isolated models.toml failed validation: " .. tostring(lerr))
    if iso_base then
      loaded._isolated_base_dir = iso_base
    end

    -- Strictly verify every root, setting/side-effect flag, and profile bin survived TOML round-trip
    H.assert_true(type(cfg.settings) == "table" and type(loaded.settings) == "table", "isolated config missing [settings]")
    for k, expected_v in pairs(cfg.settings) do
      H.assert_true(
        deep_equal(loaded.settings[k], expected_v),
        "isolated models.toml setting mismatch for " .. tostring(k)
          .. ": expected=" .. tostring(expected_v) .. ", got=" .. tostring(loaded.settings[k])
      )
    end
    if real_iso_base then
      assert_path_in_base("work_root", loaded.settings.work_root, real_iso_base)
      assert_path_in_base("cache_root", loaded.settings.cache_root, real_iso_base)
    end

    H.assert_true(type(cfg.profiles) == "table" and type(loaded.profiles) == "table", "isolated config missing [profiles]")
    for pname, exp_p in pairs(cfg.profiles) do
      local got_p = loaded.profiles[pname]
      H.assert_true(type(got_p) == "table", "isolated models.toml missing profile: " .. tostring(pname))
      H.assert_eq(got_p.tool, exp_p.tool, "isolated profile tool mismatch: " .. tostring(pname))
      H.assert_eq(got_p.model, exp_p.model, "isolated profile model mismatch: " .. tostring(pname))
      H.assert_true(type(got_p.bin) == "string" and got_p.bin ~= "", "isolated profile missing bin: " .. tostring(pname))
      H.assert_eq(got_p.bin, exp_p.bin, "isolated profile bin mismatch: " .. tostring(pname))
      if real_iso_base then
        assert_path_in_base("profile." .. tostring(pname) .. ".bin", got_p.bin, real_iso_base)
        H.assert_true(
          is_executable_file(got_p.bin),
          "isolated profile bin not executable after TOML reload for " .. tostring(pname) .. ": " .. tostring(got_p.bin)
        )
      end
    end
    for pname in pairs(loaded.profiles) do
      H.assert_true(cfg.profiles[pname] ~= nil, "isolated models.toml has unexpected extra profile: " .. tostring(pname))
    end

    return dir, loaded
  end

  -- Schema-compliant sample builders (match schemas/plan.schema.json, review.schema.json, triage.schema.json)
  function H.sample_plan(s_opts)
    s_opts = s_opts or {}
    local plan = {
      summary = s_opts.summary or "Implement module A and integrate module B",
      tasks = s_opts.tasks or {
        {
          id = "T1",
          title = "Implement module A",
          description = "Create src/a.lua and verify behavior.",
          complexity = "simple",
          complexity_reason = "Single isolated module change",
          depends_on = {},
          owns = { "src/a.lua", "tests/unit/a_test.lua" },
          test_points = { "module A returns expected output for valid input" },
          accept_cmd = "test -f src/a.lua",
          profile = "codex_sol",
        },
        {
          id = "T2",
          title = "Integrate module B with A",
          description = "Wire src/b.lua to call src/a.lua.",
          complexity = "complex",
          complexity_reason = "Cross-module integration with error handling",
          depends_on = { "T1" },
          owns = { "src/b.lua", "tests/unit/b_test.lua" },
          test_points = { "module B handles module A errors cleanly" },
          accept_cmd = "test -f src/b.lua",
          profile = "agy_neon",
        },
      },
    }
    return util.deepcopy(plan)
  end

  function H.sample_review(s_opts)
    s_opts = s_opts or {}
    local cov_ok = true
    if s_opts.test_coverage_ok ~= nil then
      cov_ok = s_opts.test_coverage_ok
    end
    local rev = {
      verdict = s_opts.verdict or "changes_requested",
      summary = s_opts.summary or "Missing empty input guard in src/a.lua",
      test_coverage_ok = cov_ok,
      findings = s_opts.findings or {
        {
          id = "F1",
          severity = "major",
          location = "src/a.lua:10",
          issue = "Does not guard against empty input string",
          suggestion = "Return nil and an error message when input is empty",
        },
      },
    }
    return util.deepcopy(rev)
  end

  function H.sample_review_pass(s_opts)
    s_opts = s_opts or {}
    local cov_ok = true
    if s_opts.test_coverage_ok ~= nil then
      cov_ok = s_opts.test_coverage_ok
    end
    return H.sample_review({
      verdict = "pass",
      summary = s_opts.summary or "All requirements and tests verified",
      test_coverage_ok = cov_ok,
      findings = s_opts.findings or {},
    })
  end

  function H.sample_triage(s_opts)
    s_opts = s_opts or {}
    local spec_reason = ""
    if s_opts.spec_change_reason ~= nil then
      spec_reason = s_opts.spec_change_reason
    end
    local tri = {
      decision = s_opts.decision or "rework",
      summary = s_opts.summary or "Fix valid major finding F1",
      spec_change_reason = spec_reason,
      items = s_opts.items or {
        {
          finding_id = "F1",
          action = "fix",
          reason = "Empty input should be rejected cleanly per contract",
        },
      },
    }
    return util.deepcopy(tri)
  end

  function H.load_unit_file(path)
    local label = "unit load: " .. util.basename(path)
    local chunk, lerr = loadfile(path)
    if not chunk then
      H.record_failure(label, "loadfile failed: " .. tostring(lerr))
      return false
    end
    local ok_run, exported = pcall(chunk)
    if not ok_run then
      H.record_failure(label, "chunk execution failed: " .. tostring(exported))
      return false
    end
    if type(exported) ~= "function" then
      H.record_failure(label, "unit file must return function(H), got " .. type(exported))
      return false
    end
    local ok_reg, rerr = pcall(exported, H)
    if not ok_reg then
      H.record_failure(label, "registration failed: " .. tostring(rerr))
      return false
    end
    return true
  end

  function H.load_unit_dir(dir)
    local label = "unit dir: " .. tostring(dir)
    if type(dir) ~= "string" or util.trim(dir) == "" then
      H.record_failure(label, "invalid unit test directory")
      return false, {}
    end
    local is_dir = rex.exec({ "test", "-d", dir })
    if not is_dir or not is_dir.ok then
      H.record_failure(label, "unit test directory does not exist or is not a directory: " .. tostring(dir))
      return false, {}
    end
    local clean_dir = (dir == "/") and "/" or dir:gsub("/+$", "")
    local r, err = rex.exec({
      "find", clean_dir,
      "-mindepth", "1", "-maxdepth", "1",
      "(", "-type", "f", "-o", "-type", "l", ")",
      "-name", "*.lua",
      "-print0",
    })
    if not r or not r.ok then
      local detail = tostring(err or (r and util.trim(r.stderr)) or "find failed")
      H.record_failure(label, "failed to list unit test directory: " .. detail)
      return false, {}
    end
    local paths = split_nul(r.stdout)
    table.sort(paths)
    local loaded = {}
    local all_ok = true
    for _, full in ipairs(paths) do
      local ok = H.load_unit_file(full)
      loaded[#loaded + 1] = full
      if not ok then all_ok = false end
    end
    return all_ok, loaded
  end

  function H.check_syntax(dirs)
    local target_dirs = dirs or {
      util.join_path(REPO_ROOT, "lua"),
      util.join_path(REPO_ROOT, "rex"),
      util.join_path(REPO_ROOT, "tests"),
    }
    local argv = { "find" }
    for _, d in ipairs(target_dirs) do
      argv[#argv + 1] = d
    end
    argv[#argv + 1] = "-type"
    argv[#argv + 1] = "f"
    argv[#argv + 1] = "-name"
    argv[#argv + 1] = "*.lua"
    argv[#argv + 1] = "-print0"

    local r, err = rex.exec(argv)
    if not r or not r.ok then
      return false, 0, { "find *.lua failed: " .. tostring(err or (r and r.stderr)) }
    end
    local files = split_nul(r.stdout)
    table.sort(files)
    local failures = {}
    for _, f in ipairs(files) do
      local chunk, lerr = loadfile(f)
      if not chunk then
        failures[#failures + 1] = f .. ": " .. tostring(lerr)
      end
    end
    return #failures == 0, #files, failures
  end

  local function caller_session_id(s_opts)
    if type(s_opts) == "table" and type(s_opts.current_session_id) == "string" and s_opts.current_session_id ~= "" then
      return s_opts.current_session_id
    end
    if type(rex) == "table" and type(rex.session_id) == "string" and rex.session_id ~= "" then
      return rex.session_id
    end
    return nil
  end

  function H.snapshot_sessions(rexc_mod, s_opts)
    local rexc = rexc_mod or require("rex_compat")
    local list = rexc.list_sessions()
    if not list or type(list.sessions) ~= "table" then
      return nil, "session.list unavailable for pre-existing session snapshot"
    end
    local existing = {}
    local labels = {}
    for _, s in ipairs(list.sessions) do
      if type(s) == "table" and type(s.session_id) == "string" and s.session_id ~= "" then
        existing[s.session_id] = true
        if type(s.label) == "string" then
          labels[s.session_id] = s.label
        end
      end
    end
    return {
      existing = existing,
      labels = labels,
      current_session_id = caller_session_id(s_opts),
    }
  end

  function H.verify_owned_session(sid, snapshot, s_opts)
    if type(sid) ~= "string" or sid == "" then
      return false, "refused: empty session_id"
    end
    if type(snapshot) ~= "table" or type(snapshot.existing) ~= "table" then
      return false, "refused: missing pre-existing session snapshot"
    end
    local cur_sid = caller_session_id(s_opts) or snapshot.current_session_id
    if cur_sid and sid == cur_sid then
      return false, "refused: session_id matches caller current session (" .. sid .. ")"
    end
    if snapshot.existing[sid] then
      return false, "refused: session_id belonged to pre-existing session snapshot (" .. sid .. ")"
    end
    return true
  end

  function H.track_session(list, sid, snapshot, s_opts)
    local ok, err = H.verify_owned_session(sid, snapshot, s_opts)
    if not ok then
      return false, err
    end
    if type(list) ~= "table" then
      return false, "refused: invalid session tracking list"
    end
    for _, existing_sid in ipairs(list) do
      if existing_sid == sid then return true end
    end
    list[#list + 1] = sid
    return true
  end

  function H.reconcile_subprocess_sessions(list, snap_before, rexc_mod, r_opts)
    r_opts = r_opts or {}
    local rexc = rexc_mod or require("rex_compat")
    local label = tostring(r_opts.label or "subprocess")
    local expected_ws = (type(r_opts.expected_workspace_label) == "string" and r_opts.expected_workspace_label ~= "")
      and r_opts.expected_workspace_label or nil
    local existing_sid = (type(r_opts.existing_session_id) == "string" and r_opts.existing_session_id ~= "")
      and r_opts.existing_session_id or nil
    local parsed_sid = (type(r_opts.parsed_session_id) == "string" and r_opts.parsed_session_id ~= "")
      and r_opts.parsed_session_id or nil
    local run_dir = (type(r_opts.run_dir) == "string" and r_opts.run_dir ~= "")
      and r_opts.run_dir or nil
    local audit_errors = (type(r_opts.audit_errors) == "table") and r_opts.audit_errors or nil

    local errs = {}
    local registered = {}
    local reg_seen = {}

    local function add_err(msg)
      local full = label .. ": " .. tostring(msg)
      errs[#errs + 1] = full
      if audit_errors then
        audit_errors[#audit_errors + 1] = full
      end
    end

    if type(snap_before) ~= "table" or type(snap_before.existing) ~= "table" then
      add_err("missing pre-call session snapshot")
      return false, registered, errs
    end

    local combined_existing = {}
    for sid, v in pairs(snap_before.existing) do
      if v then combined_existing[sid] = true end
    end
    local protected_snap = r_opts.protected or r_opts.pre_sessions
    if type(protected_snap) == "table" then
      local src = (type(protected_snap.existing) == "table") and protected_snap.existing or protected_snap
      for sid, v in pairs(src) do
        if v then combined_existing[sid] = true end
      end
    end
    local cur_sid = caller_session_id(r_opts)
      or snap_before.current_session_id
      or (type(protected_snap) == "table" and protected_snap.current_session_id)
    local combined_snap = {
      existing = combined_existing,
      current_session_id = cur_sid,
    }

    local function try_register(sid, source_desc)
      if type(sid) ~= "string" or sid == "" then return false end
      if existing_sid and sid == existing_sid then
        return true
      end
      if reg_seen[sid] then return true end
      local ok_t, terr = H.track_session(list, sid, combined_snap, { current_session_id = cur_sid })
      if not ok_t then
        add_err("refused non-owned session from " .. tostring(source_desc) .. " (" .. sid .. "): " .. tostring(terr))
        return false
      end
      reg_seen[sid] = true
      registered[#registered + 1] = sid
      return true
    end

    -- Inspect temporary run_dir/state.json if present
    local state_sid = nil
    if run_dir then
      local st_path = util.join_path(run_dir, "state.json")
      if util.file_exists(st_path) then
        local st_obj = util.read_json(st_path)
        if type(st_obj) == "table" and type(st_obj.session_id) == "string" and st_obj.session_id ~= "" then
          state_sid = st_obj.session_id
        end
      end
    end

    -- Post-call session.list diff against pre-call snapshot
    local list_after, list_err = rexc.list_sessions()
    local list_ok = (type(list_after) == "table" and type(list_after.sessions) == "table")
    if not list_ok then
      add_err("session.list unavailable after call (cannot verify session ownership or leaks): " .. tostring(list_err))
      if parsed_sid and parsed_sid ~= existing_sid then
        try_register(parsed_sid, "parsed output while session.list unavailable")
      end
      if state_sid and state_sid ~= existing_sid then
        try_register(state_sid, "state.json while session.list unavailable")
      end
      return false, registered, errs
    end

    local after_by_id = {}
    local new_sessions = {}
    for _, s in ipairs(list_after.sessions) do
      if type(s) == "table" and type(s.session_id) == "string" and s.session_id ~= "" then
        after_by_id[s.session_id] = s
        if not combined_existing[s.session_id] and (not cur_sid or s.session_id ~= cur_sid) then
          new_sessions[#new_sessions + 1] = s
        end
      end
    end

    local function check_candidate_label(sid, source_desc)
      local entry = after_by_id[sid]
      if expected_ws and entry and type(entry.label) == "string" and entry.label ~= "" and entry.label ~= expected_ws then
        add_err(string.format(
          "session %s from %s has unexpected label %q (expected %q); refused ownership",
          sid, source_desc, entry.label, expected_ws
        ))
        return false
      end
      return true
    end

    if parsed_sid and parsed_sid ~= existing_sid then
      if check_candidate_label(parsed_sid, "parsed output") then
        try_register(parsed_sid, "parsed output")
      end
    end
    if state_sid and state_sid ~= existing_sid then
      if check_candidate_label(state_sid, "state.json") then
        try_register(state_sid, "state.json")
      end
    end
    if parsed_sid and state_sid and parsed_sid ~= state_sid and parsed_sid ~= existing_sid and state_sid ~= existing_sid then
      add_err(string.format("discrepancy between parsed session_id (%s) and state.json session_id (%s)", parsed_sid, state_sid))
    end

    local unverified_new = {}
    for _, s in ipairs(new_sessions) do
      local sid = s.session_id
      if reg_seen[sid] then
        -- Already verified and registered via parsed output or state.json
      elseif expected_ws and s.label == expected_ws then
        -- Confirmed owned by unique workspace_label even when save failed or stdout JSON failed
        try_register(sid, "session.list diff matching workspace_label=" .. expected_ws)
      else
        unverified_new[#unverified_new + 1] = s
      end
    end

    if #unverified_new > 0 then
      local has_missing_label = false
      local desc_parts = {}
      for _, s in ipairs(unverified_new) do
        local slbl = (type(s.label) == "string" and s.label ~= "") and s.label or "<no-label>"
        if slbl == "<no-label>" then has_missing_label = true end
        desc_parts[#desc_parts + 1] = s.session_id .. "(label=" .. slbl .. ")"
      end
      if has_missing_label or r_opts.call_failed == true or not expected_ws then
        add_err("unverified new session(s) detected in session.list diff (not registered for destruction, preserving scene): " .. table.concat(desc_parts, ", "))
      end
    end

    if r_opts.expect_new_session == true and r_opts.call_failed ~= true and #registered == 0 then
      add_err("expected a newly created owned session, but none was confirmed")
    end

    return #errs == 0, registered, errs
  end

  function H.run_with_session_guard(list, rexc_mod, call_fn, g_opts)
    g_opts = g_opts or {}
    local rexc = rexc_mod or require("rex_compat")
    local label = tostring(g_opts.label or "subprocess")
    local audit_errors = (type(g_opts.audit_errors) == "table") and g_opts.audit_errors or nil

    local snap_before, snap_err = H.snapshot_sessions(rexc, g_opts)
    if not snap_before then
      local msg = label .. ": failed to snapshot sessions before call: " .. tostring(snap_err)
      if audit_errors then audit_errors[#audit_errors + 1] = msg end
      return {
        ok = false,
        call_ok = false,
        reconcile_ok = false,
        error = msg,
        call_error = msg,
        registered_sessions = {},
        reconcile_errors = { msg },
      }
    end

    local call_ok, exec_res, exec_err = pcall(call_fn)

    local parsed = nil
    local parse_err = nil
    local call_failed = false
    local call_error = nil

    if not call_ok then
      call_failed = true
      call_error = tostring(exec_res)
    elseif type(exec_res) == "table" and exec_res.ok ~= nil then
      if not exec_res.ok then
        call_failed = true
        call_error = "subprocess exited non-zero (code=" .. tostring(exec_res.code) .. "): "
          .. tostring((exec_res.stderr or "") .. (exec_res.stdout or ""))
      elseif g_opts.parse_json ~= false then
        local ok_dec, dec_or_err = pcall(rex.json.decode, util.trim(tostring(exec_res.stdout or "")))
        if ok_dec and type(dec_or_err) == "table" then
          parsed = dec_or_err
        else
          call_failed = true
          parse_err = "failed to decode subprocess JSON output: " .. tostring(dec_or_err)
          call_error = parse_err
        end
      end
    elseif exec_res == nil then
      call_failed = true
      call_error = "subprocess failed: " .. tostring(exec_err or "nil result")
    elseif type(exec_res) == "table" then
      parsed = exec_res
    end

    local parsed_sid = (type(parsed) == "table" and type(parsed.session_id) == "string" and parsed.session_id ~= "")
      and parsed.session_id or nil
    local effective_run_dir = g_opts.run_dir
      or (type(parsed) == "table" and type(parsed.run_dir) == "string" and parsed.run_dir) or nil

    local rec_ok, registered, rec_errs = H.reconcile_subprocess_sessions(list, snap_before, rexc, {
      label = label,
      expected_workspace_label = g_opts.expected_workspace_label,
      existing_session_id = g_opts.existing_session_id,
      parsed_session_id = parsed_sid,
      run_dir = effective_run_dir,
      protected = g_opts.protected or g_opts.pre_sessions,
      current_session_id = g_opts.current_session_id,
      audit_errors = audit_errors,
      call_failed = call_failed,
      expect_new_session = g_opts.expect_new_session,
    })

    return {
      ok = (not call_failed) and rec_ok,
      call_ok = not call_failed,
      reconcile_ok = rec_ok,
      raw = call_ok and exec_res or nil,
      parsed = parsed,
      error = call_error or (not rec_ok and table.concat(rec_errs, "; ")) or nil,
      call_error = call_error,
      parse_error = parse_err,
      registered_sessions = registered,
      reconcile_errors = rec_errs,
    }
  end

  function H.cleanup_sessions(session_ids, rexc_mod, s_opts)
    local rexc = rexc_mod or require("rex_compat")
    s_opts = s_opts or {}
    local protected_snap = s_opts.protected or s_opts.snapshot
    local protected_set = nil
    local snap_cur = nil
    if type(protected_snap) == "table" then
      if type(protected_snap.existing) == "table" then
        protected_set = protected_snap.existing
        snap_cur = protected_snap.current_session_id
      else
        protected_set = protected_snap
      end
    end
    local cur_sid = caller_session_id(s_opts) or snap_cur

    local uniq = {}
    local ordered = {}
    for _, sid in ipairs(session_ids or {}) do
      if type(sid) == "string" and sid ~= "" and not uniq[sid] then
        uniq[sid] = true
        ordered[#ordered + 1] = sid
      end
    end
    if #ordered == 0 then return true, {} end

    local errs = {}
    local eligible = {}
    for _, sid in ipairs(ordered) do
      if cur_sid and sid == cur_sid then
        errs[#errs + 1] = "refused to destroy caller current session: " .. sid
      elseif protected_set and protected_set[sid] then
        errs[#errs + 1] = "refused to destroy pre-existing session: " .. sid
      else
        eligible[#eligible + 1] = sid
      end
    end

    if #eligible == 0 then
      return #errs == 0, errs
    end

    local live_before = {}
    local list_before = rexc.list_sessions()
    if not list_before or type(list_before.sessions) ~= "table" then
      errs[#errs + 1] = "session.list unavailable before cleanup"
      return false, errs
    end
    for _, s in ipairs(list_before.sessions) do
      if s.session_id then live_before[s.session_id] = true end
    end

    for _, sid in ipairs(eligible) do
      if live_before[sid] then
        local ok_call, res, derr = pcall(rexc.destroy_session, sid)
        if not ok_call then
          errs[#errs + 1] = "destroy_session(" .. sid .. ") threw: " .. tostring(res)
        elseif res == nil then
          errs[#errs + 1] = "destroy_session(" .. sid .. ") failed: " .. tostring(derr)
        end
      end
    end

    local list_after = rexc.list_sessions()
    if not list_after or type(list_after.sessions) ~= "table" then
      errs[#errs + 1] = "session.list unavailable after cleanup verification"
      return false, errs
    end
    local still_live = {}
    for _, s in ipairs(list_after.sessions) do
      if s.session_id then still_live[s.session_id] = true end
    end
    for _, sid in ipairs(eligible) do
      if still_live[sid] then
        errs[#errs + 1] = "residual session still alive after destroy_session: " .. sid
      end
    end
    return #errs == 0, errs
  end

  function H.probe_pid_alive(pid)
    local n = tonumber(pid)
    if not n or n <= 0 or math.floor(n) ~= n then
      return "unverified", "invalid pid: " .. tostring(pid)
    end
    local r, err = rex.exec({ "env", "LC_ALL=C", "kill", "-0", tostring(n) })
    if not r then
      return "unverified", "kill -0 exec failed: " .. tostring(err or "unknown error")
    end
    if r.ok then
      return "alive"
    end
    local stderr = util.trim(tostring(r.stderr or ""))
    local lower = stderr:lower()
    if lower:find("no such process", 1, true) then
      return "exited"
    end
    if lower:find("operation not permitted", 1, true)
      or lower:find("not permitted", 1, true)
      or lower:find("eperm", 1, true)
    then
      return "unverified", "permission denied (EPERM): " .. stderr
    end
    return "unverified", "kill -0 failed (code=" .. tostring(r.code) .. "): " .. (stderr ~= "" and stderr or tostring(err or "unknown error"))
  end

  local function resolve_alive_probe(p_opts)
    p_opts = p_opts or {}
    if type(p_opts.probe_alive_fn) == "function" then
      return p_opts.probe_alive_fn
    end
    if type(p_opts.is_alive_fn) == "function" then
      local fn = p_opts.is_alive_fn
      return function(pid)
        local st, detail = fn(pid)
        if st == true then return "alive" end
        if st == false then return "exited" end
        if st == "alive" or st == "exited" or st == "unverified" then
          return st, detail
        end
        return "unverified", tostring(detail or "unexpected is_alive_fn result")
      end
    end
    return H.probe_pid_alive
  end

  local function parse_ps_identity_line(raw)
    local line = util.trim(tostring(raw or ""))
    if line == "" then return nil, "empty ps output" end
    local lstart, cmd = line:match("^(%S+%s+%S+%s+%d+%s+%d%d:%d%d:%d%d%s+%d%d%d%d)%s+(.*)$")
    if not lstart or not cmd or util.trim(cmd) == "" then
      return nil, "unparseable ps identity: " .. line
    end
    return {
      lstart = lstart:gsub("%s+", " "),
      command = util.trim(cmd),
      raw = line,
    }
  end

  local function probe_pid_identity(pid, ps_fn)
    local r, err
    if type(ps_fn) == "function" then
      r, err = ps_fn(pid)
    else
      local env_ctype = os.getenv("LC_CTYPE") or os.getenv("LANG") or ""
      local ctype = env_ctype:match("[Uu][Tt][Ff]%-?8") and env_ctype or "C.UTF-8"
      r, err = rex.exec({ "env", "-u", "LC_ALL", "LC_TIME=C", "LC_CTYPE=" .. ctype, "ps", "-ww", "-p", tostring(pid), "-o", "lstart=,command=" })
    end
    if type(r) == "table" and r.lstart and r.command then
      return {
        lstart = tostring(r.lstart):gsub("%s+", " "),
        command = util.trim(tostring(r.command)),
        raw = tostring(r.raw or (tostring(r.lstart) .. " " .. tostring(r.command))),
      }
    end
    if type(r) == "string" then
      return parse_ps_identity_line(r)
    end
    if not r or not r.ok then
      return nil, tostring(err or (r and util.trim(r.stderr)) or "ps returned non-zero")
    end
    local lines = util.split_lines(r.stdout or "")
    for _, line in ipairs(lines) do
      if util.trim(line) ~= "" then
        return parse_ps_identity_line(line)
      end
    end
    return nil, "ps returned empty stdout"
  end

  local function match_expect_cmd(cmd_str, expect_cmd)
    if expect_cmd == nil or expect_cmd == "" then return true end
    if type(cmd_str) ~= "string" or cmd_str == "" then return false end
    if type(expect_cmd) == "table" then
      for _, cand in ipairs(expect_cmd) do
        if type(cand) == "string" and cand ~= "" and match_expect_cmd(cmd_str, cand) then
          return true
        end
      end
      return false
    end
    if type(expect_cmd) ~= "string" then return false end
    if cmd_str:find(expect_cmd, 1, true) ~= nil then
      return true
    end
    if expect_cmd:sub(1, 1) == "/" then
      local real_exp = handoff.resolve_real_path(expect_cmd)
      if real_exp and real_exp ~= expect_cmd and cmd_str:find(real_exp, 1, true) ~= nil then
        return true
      end
    end
    return false
  end

  local function pid_identity_matches(entry, cur_fp)
    if type(entry) ~= "table" or type(entry.fingerprint) ~= "table" or type(cur_fp) ~= "table" then
      return false
    end
    if cur_fp.lstart ~= entry.fingerprint.lstart then
      return false
    end
    if cur_fp.command == entry.fingerprint.command then
      return true
    end
    if entry.expect_cmd ~= nil and entry.expect_cmd ~= "" then
      return match_expect_cmd(cur_fp.command, entry.expect_cmd)
    end
    return false
  end

  function H.track_pid(list, pid, label, t_opts)
    t_opts = t_opts or {}
    local n = tonumber(pid)
    if not n or n <= 0 or math.floor(n) ~= n then
      return false, "refused: invalid pid (" .. tostring(pid) .. ")"
    end
    if type(list) ~= "table" then
      return false, "refused: invalid pid tracking list"
    end
    local probe_alive = resolve_alive_probe(t_opts)

    local function upsert_entry(entry)
      for idx, item in ipairs(list) do
        if type(item) == "table" and item.pid == n then
          list[idx] = entry
          return
        end
      end
      list[#list + 1] = entry
    end

    local fp, perr
    if type(t_opts.fingerprint) == "table" and t_opts.fingerprint.lstart and t_opts.fingerprint.command then
      fp = {
        lstart = tostring(t_opts.fingerprint.lstart):gsub("%s+", " "),
        command = util.trim(tostring(t_opts.fingerprint.command)),
        raw = tostring(t_opts.fingerprint.raw or (tostring(t_opts.fingerprint.lstart) .. " " .. tostring(t_opts.fingerprint.command))),
      }
    else
      fp, perr = probe_pid_identity(n, t_opts.ps_fn)
    end
    if not fp then
      local alive_st, alive_err = probe_alive(n)
      if alive_st == "exited" then
        -- Confirmed ESRCH before tracking; do not record a bare numeric PID that could later match a reused PID.
        return true, "already_exited"
      end
      local reason
      if alive_st == "unverified" then
        reason = "cannot verify process liveness (" .. tostring(alive_err) .. ") and ps identity failed (" .. tostring(perr) .. ")"
      else
        reason = "unable to capture process identity for live pid=" .. tostring(n) .. ": " .. tostring(perr or "unknown error")
      end
      upsert_entry({
        pid = n,
        label = tostring(label or "bg"),
        fingerprint = nil,
        expect_cmd = t_opts.expect_cmd,
        identity_error = reason,
      })
      return false, reason
    end

    if t_opts.expect_cmd ~= nil and t_opts.expect_cmd ~= "" then
      if not match_expect_cmd(fp.command, t_opts.expect_cmd) then
        local reason = string.format(
          "refused: pid=%d command %q did not match expected %q",
          n, tostring(fp.command), tostring(t_opts.expect_cmd)
        )
        upsert_entry({
          pid = n,
          label = tostring(label or "bg"),
          fingerprint = nil,
          expect_cmd = t_opts.expect_cmd,
          identity_error = reason,
        })
        return false, reason
      end
    end

    upsert_entry({
      pid = n,
      label = tostring(label or "bg"),
      fingerprint = fp,
      expect_cmd = t_opts.expect_cmd,
      identity_error = nil,
    })
    return true
  end

  function H.untrack_pid(list, pid)
    if type(list) ~= "table" then return false end
    local n = tonumber(pid)
    if not n or n <= 0 or math.floor(n) ~= n then return false end
    local removed = false
    for i = #list, 1, -1 do
      local item = list[i]
      local ipid = (type(item) == "table") and tonumber(item.pid) or tonumber(item)
      if ipid == n then
        table.remove(list, i)
        removed = true
      end
    end
    return removed
  end

  function H.stop_tracked_pids(list, p_opts)
    p_opts = p_opts or {}
    local probe_alive = resolve_alive_probe(p_opts)
    local kill_fn = p_opts.kill_fn or function(sig, pid)
      return rex.exec({ "kill", "-" .. tostring(sig), tostring(pid) })
    end
    local sleep_fn = p_opts.sleep_fn or function(sec)
      if type(rex) == "table" and type(rex.sleep) == "function" then
        rex.sleep(sec)
      else
        rex.exec({ "sleep", tostring(sec) })
      end
    end
    local ps_fn = p_opts.ps_fn
    local term_polls = tonumber(p_opts.term_polls) or 20
    local kill_polls = tonumber(p_opts.kill_polls) or 10
    local poll_sec = tonumber(p_opts.poll_interval) or 0.1

    local function verify_live_identity(entry, pid)
      if type(entry) == "table" and entry.identity_error then
        return "unverified", entry.identity_error
      end
      local alive_st, alive_err = probe_alive(pid)
      if alive_st == "exited" then
        return "exited"
      end
      if alive_st == "unverified" then
        return "unverified", "unable to verify process liveness (" .. tostring(alive_err) .. ")"
      end
      if type(entry) ~= "table" or type(entry.fingerprint) ~= "table" or not entry.fingerprint.lstart or not entry.fingerprint.command then
        return "unverified", "missing recorded process fingerprint"
      end
      local cur_fp, perr = probe_pid_identity(pid, ps_fn)
      if not cur_fp then
        local alive_st2, alive_err2 = probe_alive(pid)
        if alive_st2 == "exited" then
          return "exited"
        end
        if alive_st2 == "unverified" then
          return "unverified", "unable to verify process liveness (" .. tostring(alive_err2) .. ")"
        end
        return "unverified", "unable to probe live process identity (" .. tostring(perr) .. ")"
      end
      if not pid_identity_matches(entry, cur_fp) then
        return "reused", cur_fp.raw
      end
      return "match", cur_fp.raw
    end

    local errs = {}
    for _, entry in ipairs(list or {}) do
      local pid = (type(entry) == "table") and tonumber(entry.pid) or tonumber(entry)
      local label = (type(entry) == "table" and entry.label) or "bg"
      if pid and pid > 0 then
        local st0, detail0 = verify_live_identity(entry, pid)
        if st0 == "unverified" then
          errs[#errs + 1] = string.format("refused to signal pid=%d (%s): %s", pid, tostring(label), tostring(detail0))
        elseif st0 == "match" then
          pcall(kill_fn, "TERM", pid)
          for _ = 1, term_polls do
            local pst = probe_alive(pid)
            if pst == "exited" or pst == "unverified" then break end
            sleep_fn(poll_sec)
          end
          local st1, detail1 = verify_live_identity(entry, pid)
          if st1 == "unverified" then
            errs[#errs + 1] = string.format("refused to send KILL to pid=%d (%s): %s", pid, tostring(label), tostring(detail1))
          elseif st1 == "match" then
            pcall(kill_fn, "KILL", pid)
            for _ = 1, kill_polls do
              local pst = probe_alive(pid)
              if pst == "exited" or pst == "unverified" then break end
              sleep_fn(poll_sec)
            end
            local st2, detail2 = verify_live_identity(entry, pid)
            if st2 == "match" then
              errs[#errs + 1] = string.format("tracked process still alive after TERM/KILL: pid=%d (%s)", pid, tostring(label))
            elseif st2 == "unverified" then
              errs[#errs + 1] = string.format("tracked process remained unverified after KILL: pid=%d (%s): %s", pid, tostring(label), tostring(detail2))
            end
          end
        end
        -- st0/st1/st2 == "exited" or "reused": original process confirmed exited (ESRCH) or PID reused by unrelated process, skip cleanly without signaling.
      end
    end
    return #errs == 0, errs
  end

  function H.check_no_lingering_locks(root_dir, c_opts)
    local probe_alive = resolve_alive_probe(c_opts or {})
    if type(root_dir) ~= "string" or util.trim(root_dir) == "" then
      local msg = "lock scan failed: empty root_dir"
      return false, { msg }, {}, {
        safe_to_cleanup = false,
        scan_ok = false,
        unverified_locks = {},
        alive_locks = {},
        reasons = { msg },
      }
    end
    local r, err = rex.exec({ "find", root_dir, "-type", "f", "-name", "daemon.lock", "-print0" })
    if not r or not r.ok then
      local detail = tostring(err or (r and util.trim(r.stderr)) or "find failed")
      local msg = "lock scan failed for " .. tostring(root_dir) .. ": " .. detail
      return false, { msg }, {}, {
        safe_to_cleanup = false,
        scan_ok = false,
        unverified_locks = {},
        alive_locks = {},
        reasons = { msg },
      }
    end
    local lingering = {}
    local alive_pids = {}
    local unverified_locks = {}
    local reasons = {}
    local lock_paths = split_nul(r.stdout)
    table.sort(lock_paths)
    for _, lp in ipairs(lock_paths) do
      local lk, jerr = util.read_json(lp)
      local pid = lk and tonumber(lk.pid)
      local valid_pid = (pid ~= nil and pid > 0 and math.floor(pid) == pid)
      if not valid_pid then
        local why = tostring(jerr or (lk and ("invalid pid=" .. tostring(lk.pid))) or "unreadable/corrupt lock json")
        local desc = string.format("%s (unverified pid: %s)", lp, why)
        lingering[#lingering + 1] = desc
        unverified_locks[#unverified_locks + 1] = { path = lp, reason = why }
        reasons[#reasons + 1] = desc
      else
        local alive_st, alive_err = probe_alive(pid)
        if alive_st == "exited" then
          lingering[#lingering + 1] = string.format("%s (pid=%d, alive=false)", lp, pid)
        elseif alive_st == "alive" then
          lingering[#lingering + 1] = string.format("%s (pid=%d, alive=true)", lp, pid)
          local entry = { pid = pid, path = lp, label = "daemon.lock:" .. lp }
          alive_pids[#alive_pids + 1] = entry
          reasons[#reasons + 1] = string.format("%s (live daemon pid=%d)", lp, pid)
        else
          local why = tostring(alive_err or "unable to verify pid liveness")
          local desc = string.format("%s (pid=%d, alive=unverified: %s)", lp, pid, why)
          lingering[#lingering + 1] = desc
          unverified_locks[#unverified_locks + 1] = { path = lp, pid = pid, reason = why }
          reasons[#reasons + 1] = desc
        end
      end
    end
    local safe_to_cleanup = (#alive_pids == 0) and (#unverified_locks == 0)
    local info = {
      safe_to_cleanup = safe_to_cleanup,
      scan_ok = true,
      unverified_locks = unverified_locks,
      alive_locks = alive_pids,
      reasons = reasons,
    }
    return #lingering == 0, lingering, alive_pids, info
  end

  function H.cleanup_tmpdirs_if_safe(c_opts)
    c_opts = c_opts or {}
    local reasons = {}
    if c_opts.sessions_ok == false then
      local swhy = table.concat(c_opts.session_errs or {}, "; ")
      if swhy == "" then swhy = "session cleanup or ownership verification failed" end
      reasons[#reasons + 1] = "temp session(s) not confirmed cleaned up: " .. swhy
    end
    if c_opts.pids_ok == false then
      local pwhy = table.concat(c_opts.pid_errs or {}, "; ")
      if pwhy == "" then pwhy = "stop_tracked_pids failed" end
      reasons[#reasons + 1] = "tracked background process(es) not confirmed stopped: " .. pwhy
    end
    local lock_info = c_opts.lock_info
    local alive_locks = c_opts.alive_lock_pids or (type(lock_info) == "table" and lock_info.alive_locks) or {}
    local lock_safe = (type(lock_info) == "table" and lock_info.safe_to_cleanup == true) and (#alive_locks == 0)
    if not lock_safe then
      local lwhy = (type(lock_info) == "table" and type(lock_info.reasons) == "table" and #lock_info.reasons > 0)
        and table.concat(lock_info.reasons, "; ")
        or table.concat(c_opts.lock_list or {}, "; ")
      if lwhy == "" then lwhy = "lock scan status unavailable or unverified" end
      reasons[#reasons + 1] = "lock check not confirmed safe: " .. lwhy
    end
    if #reasons > 0 then
      local where = c_opts.root_dir and (" (" .. tostring(c_opts.root_dir) .. ")") or ""
      return false, { "preserved tmpdir" .. where .. ": " .. table.concat(reasons, "; ") }, false
    end
    local ok, errs = H.cleanup_all()
    return ok, errs, true
  end

  function H.summary()
    return {
      passed = passed,
      failed = failed,
      skipped = skipped,
      errors = util.deepcopy(errors),
    }
  end

  H.new = new_harness
  return H
end

return new_harness()
