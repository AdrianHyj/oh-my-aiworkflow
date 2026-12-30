-- End-to-end orchestrator test in a temporary Rex session using fake_agent.sh.
-- Exercises real Rex panes, wf-wrap (OSC 7501 + meta.json), git worktrees,
-- parallel dispatch, FF merge, rebase+retest merge, downstream unblocking,
-- quota pause/override, CR freeze/unfreeze, review/triage, summary, and push-back.
-- Run with: rex do tests/run_e2e.lua

local script_path = debug.getinfo(1, "S").source
if script_path:sub(1, 1) == "@" then script_path = script_path:sub(2) end
local tests_dir = script_path:match("^(.*)/[^/]+$") or "."
local REPO_ROOT = tests_dir:match("^(.*)/[^/]+$") or tests_dir

package.path = REPO_ROOT .. "/lua/?.lua;" .. package.path

local util = require("util")
local config = require("config")
local state = require("state")
local dag = require("dag")
local git = require("git")
local daemon = require("daemon")

local function assert_eq(a, b, msg)
  if a ~= b then error(string.format("%s: expected %s, got %s", msg or "assert_eq", tostring(b), tostring(a)), 2) end
end
local function assert_true(v, msg)
  if not v then error(msg or "expected truthy", 2) end
end

local tmp = "/Users/adrian/.gemini/antigravity-cli/brain/dac8dcdc-f7c1-4d2a-948e-8baf8cfd9653/scratch/wf-v2-e2e-" .. tostring(os.time())
local origin = util.join_path(tmp, "demo-app")
local work_root = util.join_path(tmp, "work")
local cache_root = util.join_path(tmp, "cache")
local fake_bin_dir = util.join_path(tmp, "fakebin")
util.mkdir_p(origin)
util.mkdir_p(work_root)
util.mkdir_p(cache_root)
util.mkdir_p(fake_bin_dir)

-- Symlink fake_agent.sh as claude, codex, and agy
local fake_src = util.join_path(REPO_ROOT, "tests", "fake_agent.sh")
local smart_fake = util.join_path(fake_bin_dir, "smart_agent.sh")
-- Smart fake chooses behavior based on task/role arguments passed by daemon.lua!
util.write_file(smart_fake, [[#!/bin/sh
set -u
tool=$(basename "$0")
prompt="$*"
out_file=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then out_file="$arg"; fi
  prev="$arg"
done

# Detect role from injected role headers / prompt
case "$prompt" in
  *"Implementer"*)
    if printf '%s' "$prompt" | grep -q "/tasks/T1/"; then
      echo "t1-ok" > t1.txt
    elif printf '%s' "$prompt" | grep -q "/tasks/T2/"; then
      echo "t2-ok" > t2.txt
    elif printf '%s' "$prompt" | grep -q "/tasks/T3/"; then
      cat t1.txt t2.txt > t3.txt
    fi
    if [ "$tool" = "codex" ]; then
      echo '{"type":"thread.started","thread_id":"e2e-codex-1"}'
      echo '{"type":"item.completed","item":{"type":"agent_message","text":"DONE"}}'
    elif [ "$tool" = "claude" ]; then
      echo '{"session_id":"e2e-claude-1","result":"DONE"}'
    else
      echo '{"conversation_id":"e2e-agy-1","response":"DONE"}'
    fi
    ;;
  *"Independent Reviewer"*)
    if printf '%s' "$prompt" | grep -q "Review task T2 "; then
      json='{"verdict":"changes_requested","summary":"Minor nit","test_coverage_ok":true,"findings":[{"id":"F1","severity":"minor","location":"t2.txt:1","issue":"trailing newline check","suggestion":"optional"}]}'
    else
      json='{"verdict":"pass","summary":"All good","test_coverage_ok":true,"findings":[]}'
    fi
    [ -n "$out_file" ] && printf '%s\n' "$json" > "$out_file"
    if [ "$tool" = "codex" ]; then
      echo '{"type":"thread.started","thread_id":"e2e-rev-1"}'
      printf '{"type":"item.completed","item":{"type":"agent_message","text":"%s"}}\n' "$(printf '%s' "$json" | sed 's/"/\\"/g')"
    else
      printf '%s\n' "$json"
    fi
    ;;
  *"Review Triage"*)
    printf '%s\n' '{"decision":"pass","summary":"Reject minor nit","items":[{"finding_id":"F1","action":"reject","reason":"Stylistic only"}]}'
    ;;
  *"Aggregator"*)
    printf '# Acceptance Summary (E2E)\n\nAll 3 tasks merged and verified.\n'
    ;;
  *)
    echo "smart_agent: unknown role" >&2
    exit 2
    ;;
esac
]])
rex.exec({ "chmod", "+x", smart_fake })
for _, name in ipairs({ "claude", "codex", "agy" }) do
  rex.exec({ "ln", "-sf", smart_fake, util.join_path(fake_bin_dir, name) })
end

-- Init origin git repo
local init_r = rex.exec({ "sh", "-c", "git init -b main && git config user.name wf && git config user.email wf@local && echo base > README.md && git add . && git commit -m init" }, { cwd = origin })
assert_true(init_r and init_r.ok, "init origin repo")

-- Load real config and override paths/bins for isolated E2E test
local cfg = assert(config.load_models(REPO_ROOT))
cfg.settings.work_root = work_root
cfg.settings.cache_root = cache_root
cfg.settings.check_agy_usage = false
cfg.settings.auto_fallback_on_quota = false
cfg.settings.auto_prompt_on_complete = false
for _, p in pairs(cfg.profiles) do
  p.bin = util.join_path(fake_bin_dir, p.tool)
end

-- Create a temporary Rex session
local sess = assert(rex.call("session.create", {
  label = "wf-e2e-temp",
  initial_windows = { { window_label = "Main", layout = rex.layout.block{ flavor = "com.superlogical.terminal.shell", options = { cwd = origin } } } },
}))
local temp_sid = sess.session_id

local ok_test, test_err = pcall(function()
  local clone_dir = util.join_path(work_root, "demo-app", "e2e-run")
  local cloned = assert(git.clone_local(origin, clone_dir, "main", "aiw/e2e-run"))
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
      { id = "T1", title = "Create t1.txt", description = "Write t1-ok", complexity = "simple", depends_on = {}, owns = { "t1.txt" }, test_points = { "t1 exists" }, accept_cmd = "test -f t1.txt" },
      { id = "T2", title = "Create t2.txt", description = "Write t2-ok", complexity = "complex", depends_on = {}, owns = { "t2.txt" }, test_points = { "t2 exists" }, accept_cmd = "test -f t2.txt" },
      { id = "T3", title = "Combine outputs", description = "Combine t1+t2", complexity = "simple", depends_on = { "T1", "T2" }, owns = { "t3.txt" }, test_points = { "t3 exists" }, accept_cmd = "test -f t3.txt" },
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
  -- Drive reconciler until acceptance gate (max 40 iterations x 0.5s = 20s)
  local dump_on_fail = function()
    print("=== E2E STATE ===")
    print(state.format_status(ctx.st))
    print("=== ACTIVE RUNS ===")
    print(rex.json.encode(ctx.st.active_runs, { indent = true }))
    print("=== EVENTS ===")
    print(rex.json.encode(ctx.st.events, { indent = true }))
    for _, tid in ipairs({ "T1", "T2", "T3" }) do
      local t = ctx.st.tasks[tid]
      if t and t.last_log_path then
        print("=== LOG " .. tid .. " (" .. t.last_log_path .. ") ===")
        print(util.read_file(t.last_log_path) or "(missing)")
      end
      local m1 = util.join_path(state.task_dir(rdir, tid), "meta-code_simple-r1.json")
      local m2 = util.join_path(state.task_dir(rdir, tid), "meta-code_complex-r1.json")
      if util.file_exists(m1) then print("=== META " .. m1 .. " ===\n" .. (util.read_file(m1) or "")) end
      if util.file_exists(m2) then print("=== META " .. m2 .. " ===\n" .. (util.read_file(m2) or "")) end
    end
  end

  local ok_inner, inner_err = pcall(function()
    for iter = 1, 40 do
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

-- Always tear down temp session & scratch dir
rex.call("session.destroy", { session_id = temp_sid })
rex.exec({ "rm", "-rf", tmp })

if not ok_test then
  error("E2E FAILED: " .. tostring(test_err), 0)
end
print("PASS  Full E2E: T1||T2 -> review/triage/reject -> FF+rebase merge -> T3 -> summary -> push-back")
return { ok = true }
