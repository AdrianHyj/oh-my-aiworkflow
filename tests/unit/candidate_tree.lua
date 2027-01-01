-- Unit tests for T2: candidate_tree, base_sha diffing, -z path parsing,
-- diff-only conflict marker detection, 1 MiB truncation, and reviewed_tree verification.
-- NOTE: Never place literal 7-char conflict markers or standalone 7-equals lines in source/test files.

local util = require("util")
local git = require("git")
local verify = require("verify")
local state = require("state")
local daemon = require("daemon")
local rexc = require("rex_compat")

local LT7 = string.rep("<", 7)
local EQ7 = string.rep("=", 7)
local GT7 = string.rep(">", 7)

return function(H)
  local test = H.test
  local assert_eq = H.assert_eq
  local assert_true = H.assert_true

  local function run_sh(cwd, cmd)
    local r = rex.exec({ "sh", "-c", cmd }, { cwd = cwd })
    assert_true(r and r.ok, "shell failed: " .. cmd .. " -> " .. tostring(r and r.stderr))
    return r.stdout or ""
  end

  local function git_index_path(wt_dir)
    local r = rex.exec({ "git", "--no-optional-locks", "rev-parse", "--git-path", "index" }, { cwd = wt_dir })
    assert_true(r and r.ok, "rev-parse --git-path index failed")
    local p = util.trim(r.stdout)
    if p:sub(1, 1) ~= "/" then
      return util.normalize_path(util.join_path(wt_dir, p))
    end
    return util.normalize_path(p)
  end

  local function make_daemon_fixture(tmp, opts)
    opts = opts or {}
    local cfg = H.make_cfg(tmp)
    local origin = H.git_repo(util.join_path(tmp, "origin"), {
      files = opts.files or {
        ["src/a.lua"] = "return 1\n",
        ["README.md"] = "hello\n",
      },
    })
    local clone_dir = util.join_path(cfg.settings.work_root, "demo", "work1")
    local demand = "aiw/work1"
    local cloned, cerr = git.clone_local(origin, clone_dir, "main", demand)
    assert_true(cloned ~= nil, "clone_local failed: " .. tostring(cerr))

    local wt_dir = util.normalize_path(clone_dir) .. ".worktrees/1"
    local wt, werr = git.ensure_worktree(clone_dir, wt_dir, demand .. "-T1", demand)
    assert_true(wt ~= nil, "ensure_worktree failed: " .. tostring(werr))

    local rdir = state.run_dir(cfg, "demo", "work1")
    util.mkdir_p(rdir)
    local st = state.new_state{
      project = "demo",
      work = "work1",
      origin_repo = origin,
      clone_dir = clone_dir,
      base_branch = "main",
      branch = demand,
      spec_path = util.join_path(clone_dir, "docs/work1/01-spec.md"),
    }
    st.stage = "working"
    st.task_order = { "T1" }
    st.tasks = {
      T1 = {
        id = "T1",
        title = "Demo task",
        description = "Test candidate tree",
        complexity = "simple",
        status = "working",
        round = 1,
        depends_on = {},
        owns = opts.owns or { "src/a.lua" },
        test_points = { "works" },
        accept_cmd = opts.accept_cmd or "true",
        worktree_slot = 1,
        worktree_dir = wt.worktree_dir,
        task_branch = wt.branch,
        base_sha = wt.base_sha,
      },
    }
    assert_true(state.save(rdir, st))
    return { cfg = cfg, st = st, rdir = rdir }, origin, clone_dir, wt
  end

  -- 1. Worker commits directly -> patch, changed_files, scope drift, lockfiles, conflict check all still see it
  test("candidate_tree: worker self-commit still appears in patch, changed_files, and scope drift", function()
    local tmp = H.tmpdir("t2-self-commit")
    local cfg = H.make_cfg(tmp)
    local repo, base_sha = H.git_repo(util.join_path(tmp, "repo"), {
      files = {
        ["src/a.lua"] = "return 1\n",
      },
    })

    -- Worker edits an owned file and commits an outside file + lockfile directly
    assert_true(util.write_file(util.join_path(repo, "outside_committed.txt"), "sneaky-change\n"))
    assert_true(util.write_file(util.join_path(repo, "package-lock.json"), '{"lock":true}\n'))
    run_sh(repo, "git add outside_committed.txt package-lock.json && git commit -m 'worker self commit'")

    -- Working tree is now completely clean relative to HEAD!
    assert_eq(run_sh(repo, "git status --porcelain"), "", "working tree clean after worker commit")

    local diff_path = util.join_path(tmp, "diff-1.patch")
    local task = { id = "T1", owns = { "src/" }, base_sha = base_sha }
    local info, err = verify.collect_diff_and_scope(repo, diff_path, task, cfg)
    assert_true(info ~= nil, "collect_diff_and_scope failed: " .. tostring(err))

    assert_true(util.contains(info.changed_files, "outside_committed.txt"), "changed_files includes self-committed file")
    assert_true(util.contains(info.changed_files, "package-lock.json"), "changed_files includes self-committed lockfile")
    assert_eq(info.drift.ok, false, "scope drift detects self-committed outside file")
    assert_true(util.contains(info.drift.outside, "outside_committed.txt"), "drift.outside has outside_committed.txt")
    assert_true(util.contains(info.drift.lockfiles, "package-lock.json"), "drift.lockfiles has package-lock.json")

    local patch = assert(util.read_file(diff_path))
    local first_line = util.split_lines(patch)[1] or ""
    assert_true(first_line:find("base: " .. base_sha, 1, true) ~= nil, "patch first line has base_sha")
    assert_true(first_line:find("tree: " .. info.tree, 1, true) ~= nil, "patch first line has tree")
    assert_true(patch:find("outside_committed.txt", 1, true) ~= nil, "patch mentions outside_committed.txt")
    assert_true(patch:find("+sneaky-change", 1, true) ~= nil, "patch includes self-committed content")

    -- Also verify worker self-commit + additional uncommitted edit both appear
    assert_true(util.write_file(util.join_path(repo, "src/a.lua"), "return 2\n"))
    local info2 = assert(verify.collect_diff_and_scope(repo, diff_path, task, cfg))
    assert_true(util.contains(info2.changed_files, "outside_committed.txt"), "still includes committed file")
    assert_true(util.contains(info2.changed_files, "src/a.lua"), "also includes uncommitted edit")
  end)

  -- 2. Accept command producing an unignored file -> appears in review patch and reviewed_tree
  test("candidate_tree: unignored file generated by accept_cmd appears in review patch and reviewed_tree", function()
    local tmp = H.tmpdir("t2-accept-artifact")
    local ctx, _, _, wt = make_daemon_fixture(tmp, {
      owns = { "src/a.lua" },
      accept_cmd = "printf 'junit-report-body\\n' > report.xml",
    })

    local spawned = {}
    H.stub(rexc, "spawn_pane", function(opts)
      spawned[#spawned + 1] = opts
      return { block_id = "blk-" .. #spawned, window_id = "win-1", detached = true }
    end)

    assert_true(util.write_file(util.join_path(wt.worktree_dir, "src/a.lua"), "return 42\n"))
    local pre_cand = assert(git.candidate_tree(wt.worktree_dir, wt.base_sha, nil, { tree_only = true }))

    daemon.handle_code_done(ctx, { task_id = "T1", round = 1, role = "code_simple" })

    local task = ctx.st.tasks.T1
    assert_eq(task.status, "reviewing", "task moved to reviewing after accept_cmd passed")
    assert_eq(#spawned, 1, "review run spawned once")
    assert_true(type(task.reviewed_tree) == "string" and task.reviewed_tree ~= "", "reviewed_tree recorded")
    assert_true(task.reviewed_tree ~= pre_cand.tree, "reviewed_tree reflects post-accept worktree with report.xml")

    local post_cand = assert(git.candidate_tree(wt.worktree_dir, wt.base_sha, nil, { tree_only = true }))
    assert_eq(task.reviewed_tree, post_cand.tree, "reviewed_tree matches exact post-accept candidate tree")

    local diff_path = util.join_path(state.task_dir(ctx.rdir, "T1"), "diff-1.patch")
    local patch = assert(util.read_file(diff_path))
    assert_true(patch:find("report.xml", 1, true) ~= nil, "review patch includes accept-generated report.xml")
    assert_true(patch:find("+junit-report-body", 1, true) ~= nil, "review patch includes report.xml content")
    assert_true(patch:find("+return 42", 1, true) ~= nil, "review patch includes src/a.lua change")
    assert_true(util.contains(task.scope_drift or {}, "report.xml"), "accept-generated unowned file flagged in scope_drift")
  end)

  -- 3. Modifying 1 byte after review -> finish_and_merge_task refuses commit & re-verifies once; 2nd mismatch stops at gate
  test("candidate_tree: post-review 1-byte mutation re-verifies once without committing, 2nd mismatch stops at gate", function()
    local tmp = H.tmpdir("t2-tree-mismatch")
    local count_file = util.join_path(tmp, "accept-count.txt")
    local ctx, _, clone_dir, wt = make_daemon_fixture(tmp, {
      owns = { "src/a.lua" },
      accept_cmd = "printf x >> " .. util.shell_quote(count_file),
    })

    local spawned = {}
    H.stub(rexc, "spawn_pane", function(opts)
      spawned[#spawned + 1] = opts
      return { block_id = "blk-" .. #spawned, window_id = "win-1", detached = true }
    end)

    -- Round 1 code done -> accept_cmd runs (#1) -> reviewed_tree recorded -> review spawned (#1)
    assert_true(util.write_file(util.join_path(wt.worktree_dir, "src/a.lua"), "return 10\n"))
    daemon.handle_code_done(ctx, { task_id = "T1", round = 1, role = "code_simple" })

    local task = ctx.st.tasks.T1
    local tree1 = task.reviewed_tree
    assert_eq(task.status, "reviewing", "initial reviewing state")
    assert_eq(#spawned, 1, "first review spawned")
    assert_eq(#(util.read_file(count_file) or ""), 1, "accept_cmd ran once")

    local head_before = git.head_sha(wt.worktree_dir)
    local demand_before = git.head_sha(clone_dir, ctx.st.branch)

    -- Mutate 1 byte AFTER review!
    assert_true(util.write_file(util.join_path(wt.worktree_dir, "src/a.lua"), "return 11\n"))
    daemon.finish_and_merge_task(ctx, "T1")

    -- Must NOT commit; must loop back to accept + review once
    assert_eq(git.head_sha(wt.worktree_dir), head_before, "1st mismatch did not commit worktree")
    assert_eq(git.head_sha(clone_dir, ctx.st.branch), demand_before, "1st mismatch did not advance demand branch")
    assert_eq(task.status, "reviewing", "1st mismatch returned through accept to reviewing")
    assert_eq(task.tree_mismatch_count, 1, "mismatch count incremented to 1")
    assert_eq(#(util.read_file(count_file) or ""), 2, "accept_cmd re-ran for 1st mismatch")
    assert_eq(#spawned, 2, "review re-spawned for 1st mismatch")
    assert_true(task.reviewed_tree ~= tree1, "reviewed_tree updated to post-mutation tree")
    assert_eq(ctx.st.waiting_human, false, "not halted on 1st mismatch")

    -- Mutate 1 byte a SECOND time in the same round!
    assert_true(util.write_file(util.join_path(wt.worktree_dir, "src/a.lua"), "return 12\n"))
    daemon.finish_and_merge_task(ctx, "T1")

    -- Must NOT commit, must NOT re-run accept/review again, MUST stop at gate!
    assert_eq(git.head_sha(wt.worktree_dir), head_before, "2nd mismatch did not commit worktree")
    assert_eq(git.head_sha(clone_dir, ctx.st.branch), demand_before, "2nd mismatch did not advance demand branch")
    assert_eq(#(util.read_file(count_file) or ""), 2, "accept_cmd did not run a 3rd time")
    assert_eq(#spawned, 2, "review did not spawn a 3rd time")
    assert_eq(task.status, "waiting", "task stopped in waiting state")
    assert_eq(task.waiting_human, true, "task waiting_human set")
    assert_eq(ctx.st.waiting_human, true, "run waiting_human set")
    assert_eq(ctx.st.waiting_kind, "tree_mismatch", "gate waiting_kind is tree_mismatch")
    assert_eq(task.tree_mismatch_count, 2, "mismatch count is 2")

    -- Now verify happy path in a clean fixture: unchanged tree commits exact reviewed_tree
    local tmp2 = H.tmpdir("t2-tree-match-ok")
    local ctx2, _, clone_dir2, wt2 = make_daemon_fixture(tmp2, { owns = { "src/a.lua" } })
    assert_true(util.write_file(util.join_path(wt2.worktree_dir, "src/a.lua"), "return 99\n"))
    daemon.handle_code_done(ctx2, { task_id = "T1", round = 1, role = "code_simple" })
    local expected_tree = ctx2.st.tasks.T1.reviewed_tree
    daemon.finish_and_merge_task(ctx2, "T1")
    assert_eq(ctx2.st.tasks.T1.status, "done", "matching tree merges cleanly")
    local merged_tree = util.trim(run_sh(clone_dir2, "git rev-parse " .. ctx2.st.branch .. "^{tree}"))
    assert_eq(merged_tree, expected_tree, "merged commit tree equals reviewed_tree byte-for-byte")
  end)

  -- 4. Chinese + spaced filenames (added, modified, deleted, leading/trailing spaces) + conflict -z list
  test("candidate_tree: Chinese and spaced filenames appear verbatim across add, modify, delete, and conflicts", function()
    local tmp = H.tmpdir("t2-cjk-spaces")
    local cfg = H.make_cfg(tmp)
    local mod_rel = "数据 目录/配置 项.txt"
    local del_rel = "旧 文件/待删 除.txt"
    local add_rel = "说明 文档/新增 文件.md"
    local pad_rel = " 前后空格 文件 .txt"
    local conflict_rel = " 冲突 文档/共享 文件 .txt"

    local origin = H.git_repo(util.join_path(tmp, "origin"), {
      files = {
        [mod_rel] = "旧值\n",
        [del_rel] = "待删除正文\n",
        [conflict_rel] = "初始行\n",
      },
    })
    local base_sha = git.head_sha(origin)

    -- Modify, delete, add Chinese + spaced + leading/trailing-space files
    assert_true(util.write_file(util.join_path(origin, mod_rel), "新值\n"))
    assert_true(os.remove(util.join_path(origin, del_rel)))
    util.mkdir_p(util.dirname(util.join_path(origin, add_rel)))
    assert_true(util.write_file(util.join_path(origin, add_rel), "新增中文正文\n"))
    assert_true(util.write_file(util.join_path(origin, pad_rel), "spaced-content\n"))

    local diff_path = util.join_path(tmp, "cjk.patch")
    local task = { id = "T1", owns = { "说明 文档/" }, base_sha = base_sha }
    local info, err = verify.collect_diff_and_scope(origin, diff_path, task, cfg)
    assert_true(info ~= nil, "collect failed: " .. tostring(err))

    assert_true(util.contains(info.changed_files, mod_rel), "modified Chinese/spaced name preserved")
    assert_true(util.contains(info.changed_files, del_rel), "deleted Chinese/spaced name preserved")
    assert_true(util.contains(info.changed_files, add_rel), "added Chinese/spaced name preserved")
    assert_true(util.contains(info.changed_files, pad_rel), "leading/trailing space filename preserved")

    -- Scope drift: owned Chinese dir covered, unowned Chinese/spaced files reported verbatim
    assert_eq(info.drift.ok, false, "unowned files detected")
    assert_true(not util.contains(info.drift.outside, add_rel), "owned Chinese dir file not flagged")
    assert_true(util.contains(info.drift.outside, mod_rel), "unowned modified Chinese file flagged")
    assert_true(util.contains(info.drift.outside, del_rel), "unowned deleted Chinese file flagged")
    assert_true(util.contains(info.drift.outside, pad_rel), "unowned padded-space file flagged")

    local patch = assert(util.read_file(diff_path))
    assert_true(patch:find(mod_rel, 1, true) ~= nil, "patch shows modified Chinese/spaced name unquoted")
    assert_true(patch:find(del_rel, 1, true) ~= nil, "patch shows deleted Chinese/spaced name unquoted")
    assert_true(patch:find(add_rel, 1, true) ~= nil, "patch shows added Chinese/spaced name unquoted")
    assert_true(patch:find(pad_rel, 1, true) ~= nil, "patch shows padded-space name unquoted")
    assert_true(patch:find("+新增中文正文", 1, true) ~= nil, "added Chinese file content visible")
    assert_true(patch:find("+spaced-content", 1, true) ~= nil, "padded-space file content visible")
    assert_true(patch:find("-旧值", 1, true) ~= nil and patch:find("+新值", 1, true) ~= nil, "modified Chinese diff visible")
    assert_true(patch:find("-待删除正文", 1, true) ~= nil, "deleted Chinese file content visible")

    -- Also test prepare_merge conflict list uses -z on Chinese + spaced filename
    local origin2 = H.git_repo(util.join_path(tmp, "origin2"), {
      files = { [conflict_rel] = "初始行\n" },
    })
    local clone2 = util.join_path(tmp, "clone2")
    assert_true(git.clone_local(origin2, clone2, "main", "aiw/cjk") ~= nil)
    local w1 = assert(git.ensure_worktree(clone2, util.join_path(tmp, "w1"), "aiw/cjk-T1", "aiw/cjk"))
    local w2 = assert(git.ensure_worktree(clone2, util.join_path(tmp, "w2"), "aiw/cjk-T2", "aiw/cjk"))
    assert_true(util.write_file(util.join_path(w1.worktree_dir, conflict_rel), "T1版本\n"))
    assert_true(git.commit_all(w1.worktree_dir, "T1") ~= nil)
    local pm1 = assert(git.prepare_merge(clone2, w1.worktree_dir, "aiw/cjk", "aiw/cjk-T1", w1.base_sha, "T1"))
    assert_true(git.advance_demand_branch(clone2, "aiw/cjk", pm1.demand_sha, pm1.task_sha) ~= nil)

    assert_true(util.write_file(util.join_path(w2.worktree_dir, conflict_rel), "T2版本\n"))
    assert_true(git.commit_all(w2.worktree_dir, "T2") ~= nil)
    local pm2 = assert(git.prepare_merge(clone2, w2.worktree_dir, "aiw/cjk", "aiw/cjk-T2", w2.base_sha, "T2"))
    assert_eq(pm2.status, "conflict", "conflict triggered on Chinese/spaced file")
    assert_true(util.contains(pm2.conflicts, conflict_rel), "prepare_merge -z conflict list preserves exact Chinese/spaced name")
  end)

  -- 5. Symlink outside tree shows only target path (no secret body); binary file omits raw payload
  test("candidate_tree: external symlink shows link target only and binary file omits body", function()
    local tmp = H.tmpdir("t2-symlink-binary")
    local cfg = H.make_cfg(tmp)
    local outside_secret = util.join_path(tmp, "outside-secret.txt")
    assert_true(util.write_file(outside_secret, "TOP_SECRET_OUTSIDE_CONTENT_DO_NOT_LEAK\n"))

    local repo, base_sha = H.git_repo(util.join_path(tmp, "repo"))
    local ln_r = rex.exec({ "ln", "-s", outside_secret, util.join_path(repo, "ext_link") })
    assert_true(ln_r and ln_r.ok, "ln -s failed")

    local bin_payload = "\0\1\2\3\4BINARY_SECRET_PAYLOAD_999\0\255\254\0"
    assert_true(util.write_file(util.join_path(repo, "data.bin"), bin_payload))

    local diff_path = util.join_path(tmp, "sym-bin.patch")
    local info = assert(verify.collect_diff_and_scope(repo, diff_path, { id = "T1", owns = { "ext_link", "data.bin" }, base_sha = base_sha }, cfg))

    assert_true(util.contains(info.changed_files, "ext_link"), "changed_files has symlink")
    assert_true(util.contains(info.changed_files, "data.bin"), "changed_files has binary file")

    local patch = assert(util.read_file(diff_path))
    assert_true(patch:find("new file mode 120000", 1, true) ~= nil, "symlink mode 120000 shown")
    assert_true(patch:find(outside_secret, 1, true) ~= nil, "symlink target path shown")
    assert_true(patch:find("TOP_SECRET_OUTSIDE_CONTENT_DO_NOT_LEAK", 1, true) == nil, "symlink target body NOT leaked")
    assert_true(patch:find("Binary files", 1, true) ~= nil, "binary file marked as binary")
    assert_true(patch:find("BINARY_SECRET_PAYLOAD_999", 1, true) == nil, "binary file body NOT emitted")
  end)

  -- 6. Conflict marker scanning: 7-equals headings pass; full & separator-less conflict blocks fail
  test("candidate_tree: 7-equals headings allowed while full and separator-less conflict blocks rejected", function()
    local tmp = H.tmpdir("t2-conflict-markers")
    local cfg = H.make_cfg(tmp)

    local existing_doc = "Changes\n" .. EQ7 .. "\n\n- initial item\n\n" .. LT7 .. " historical-doc-example\n"
    local repo, base_sha = H.git_repo(util.join_path(tmp, "repo"), {
      files = {
        ["CHANGES.rst"] = existing_doc,
      },
    })

    -- 6a: Existing 7-equals heading (and pre-existing historical marker) + edit elsewhere -> PASS
    assert_true(util.write_file(util.join_path(repo, "CHANGES.rst"), existing_doc .. "- added bullet\n"))
    local info_a = assert(verify.collect_diff_and_scope(repo, util.join_path(tmp, "a.patch"), { id = "T1", owns = { "CHANGES.rst" }, base_sha = base_sha }, cfg))
    assert_eq(info_a.has_conflict_markers, false, "existing 7-equals heading and unchanged marker pass")

    -- 6b: Newly added 7-equals heading -> PASS (including commit_all!)
    local new_doc = "Roadmap\n" .. EQ7 .. "\n\n- milestone 1\n"
    assert_true(util.write_file(util.join_path(repo, "ROADMAP.rst"), new_doc))
    local info_b = assert(verify.collect_diff_and_scope(repo, util.join_path(tmp, "b.patch"), { id = "T1", owns = { "CHANGES.rst", "ROADMAP.rst" }, base_sha = base_sha }, cfg))
    assert_eq(info_b.has_conflict_markers, false, "newly added 7-equals heading passes")
    local c_ok, c_err = git.commit_all(repo, "add roadmap with 7-equals heading")
    assert_true(c_ok ~= nil, "commit_all allows 7-equals heading: " .. tostring(c_err))

    -- 6c: Full conflict block -> REJECTED
    local base2 = git.head_sha(repo)
    local full_block = "line1\n" .. LT7 .. " HEAD\nours\n" .. EQ7 .. "\ntheirs\n" .. GT7 .. " feature\n"
    assert_true(util.write_file(util.join_path(repo, "full.txt"), full_block))
    local info_c = assert(verify.collect_diff_and_scope(repo, util.join_path(tmp, "c.patch"), { id = "T1", owns = { "full.txt" }, base_sha = base2 }, cfg))
    assert_eq(info_c.has_conflict_markers, true, "full conflict block rejected")
    assert_true(#info_c.conflict_marker_hits >= 1 and info_c.conflict_marker_hits[1]:find("full.txt:2", 1, true) ~= nil, "hit reports file and line")

    -- 6d: Residual conflict block with separator line deleted -> REJECTED
    os.remove(util.join_path(repo, "full.txt"))
    local no_sep_block = "ok\n" .. LT7 .. " HEAD\nours\ntheirs\n" .. GT7 .. " feature\n"
    assert_true(util.write_file(util.join_path(repo, "residual.txt"), no_sep_block))
    local info_d = assert(verify.collect_diff_and_scope(repo, util.join_path(tmp, "d.patch"), { id = "T1", owns = { "residual.txt" }, base_sha = base2 }, cfg))
    assert_eq(info_d.has_conflict_markers, true, "separator-less residual conflict block rejected")

    -- 6e: Only closing marker left -> REJECTED
    assert_true(util.write_file(util.join_path(repo, "residual.txt"), "ok\n" .. GT7 .. " feature\n"))
    local info_e = assert(verify.collect_diff_and_scope(repo, util.join_path(tmp, "e.patch"), { id = "T1", owns = { "residual.txt" }, base_sha = base2 }, cfg))
    assert_eq(info_e.has_conflict_markers, true, "orphan closing conflict marker rejected")

    -- 6f: Conflict marker inside Chinese + spaced file reports exact filename
    os.remove(util.join_path(repo, "residual.txt"))
    local cjk_conflict = " 中文 冲突 .txt"
    assert_true(util.write_file(util.join_path(repo, cjk_conflict), LT7 .. " HEAD\nbody\n"))
    local info_f = assert(verify.collect_diff_and_scope(repo, util.join_path(tmp, "f.patch"), { id = "T1", owns = { cjk_conflict }, base_sha = base2 }, cfg))
    assert_eq(info_f.has_conflict_markers, true, "conflict marker in Chinese/spaced file detected")
    assert_eq(info_f.conflict_marker_hits[1], cjk_conflict .. ":1", "conflict hit preserves exact Chinese/spaced filename without trailing tab")
  end)

  -- 7. Real Git index bytes and git status remain untouched before/after collection
  test("candidate_tree: real git index and git status are byte-for-byte unchanged", function()
    local tmp = H.tmpdir("t2-real-index-intact")
    local cfg = H.make_cfg(tmp)
    local repo, base_sha = H.git_repo(util.join_path(tmp, "repo"), {
      files = {
        ["staged.txt"] = "v0\n",
        ["mod.txt"] = "m0\n",
        ["del.txt"] = "d0\n",
      },
    })

    -- Create mixed index/worktree state: staged vs unstaged divergence, untracked, deleted
    assert_true(util.write_file(util.join_path(repo, "staged.txt"), "v1-staged\n"))
    run_sh(repo, "git add staged.txt")
    assert_true(util.write_file(util.join_path(repo, "staged.txt"), "v2-worktree\n"))
    assert_true(util.write_file(util.join_path(repo, "mod.txt"), "m1-unstaged\n"))
    assert_true(util.write_file(util.join_path(repo, "untracked.txt"), "brand-new\n"))
    assert_true(os.remove(util.join_path(repo, "del.txt")))

    local idx_file = git_index_path(repo)
    local idx_before = assert(util.read_file(idx_file))
    local status_before = run_sh(repo, "git --no-optional-locks status --porcelain=v1 -z")
    local stage_before = run_sh(repo, "git --no-optional-locks ls-files --stage")

    local custom_idx = util.join_path(tmp, "temp-candidate.idx")
    local cand = assert(git.candidate_tree(repo, base_sha, custom_idx))
    assert_true(type(cand.tree) == "string" and #cand.tree >= 40, "got valid tree SHA")
    assert_eq(util.file_exists(custom_idx), false, "custom temp index cleaned up after write-tree")

    local info = assert(verify.collect_diff_and_scope(repo, util.join_path(tmp, "intact.patch"), { id = "T1", owns = { "staged.txt", "mod.txt", "untracked.txt", "del.txt" }, base_sha = base_sha }, cfg))
    assert_eq(info.tree, cand.tree, "collect_diff_and_scope produces identical tree")

    local idx_after = assert(util.read_file(idx_file))
    local status_after = run_sh(repo, "git --no-optional-locks status --porcelain=v1 -z")
    local stage_after = run_sh(repo, "git --no-optional-locks ls-files --stage")

    assert_eq(idx_after, idx_before, "real .git/index bytes unchanged")
    assert_eq(status_after, status_before, "git status --porcelain -z unchanged")
    assert_eq(stage_after, stage_before, "git ls-files --stage unchanged")
  end)

  -- 8. After rebase, patch still contains full task diff; legacy state missing base_sha / reviewed_tree does not crash
  test("candidate_tree: post-rebase patch has full task changes and legacy state without base_sha/reviewed_tree works", function()
    local tmp = H.tmpdir("t2-rebase-and-legacy")
    local cfg = H.make_cfg(tmp)
    local origin = H.git_repo(util.join_path(tmp, "origin"), {
      files = {
        ["base.txt"] = "base\n",
        ["t2_b.txt"] = "orig-b\n",
      },
    })
    local clone_dir = util.join_path(cfg.settings.work_root, "demo", "rebase-work")
    local demand = "aiw/rebase-work"
    assert_true(git.clone_local(origin, clone_dir, "main", demand) ~= nil)

    local wt1 = assert(git.ensure_worktree(clone_dir, util.join_path(tmp, "wt1"), demand .. "-T1", demand))
    local wt2 = assert(git.ensure_worktree(clone_dir, util.join_path(tmp, "wt2"), demand .. "-T2", demand))

    -- T1 merges first and moves demand_branch
    assert_true(util.write_file(util.join_path(wt1.worktree_dir, "t1.txt"), "from-T1\n"))
    assert_true(git.commit_all(wt1.worktree_dir, "T1") ~= nil)
    local pm1 = assert(git.prepare_merge(clone_dir, wt1.worktree_dir, demand, wt1.branch, wt1.base_sha, "T1"))
    assert_true(git.advance_demand_branch(clone_dir, demand, pm1.demand_sha, pm1.task_sha) ~= nil)

    -- T2 modifies two files, commits, and rebases onto moved demand_branch
    assert_true(util.write_file(util.join_path(wt2.worktree_dir, "t2_a.txt"), "part-a\n"))
    assert_true(util.write_file(util.join_path(wt2.worktree_dir, "t2_b.txt"), "part-b-v1\n"))
    assert_true(git.commit_all(wt2.worktree_dir, "T2 initial") ~= nil)

    local pm2 = assert(git.prepare_merge(clone_dir, wt2.worktree_dir, demand, wt2.branch, wt2.base_sha, "T2"))
    assert_eq(pm2.status, "needs_retest", "T2 rebased cleanly onto moved demand")

    -- Simulate merge_test failure -> task.base_sha updated to pm2.demand_sha -> rework edits only 1 line of t2_b.txt
    local task_t2 = { id = "T2", owns = { "t2_a.txt", "t2_b.txt" }, base_sha = pm2.demand_sha }
    assert_true(util.write_file(util.join_path(wt2.worktree_dir, "t2_b.txt"), "part-b-v2\n"))

    local diff_path = util.join_path(tmp, "rebased.patch")
    local info = assert(verify.collect_diff_and_scope(wt2.worktree_dir, diff_path, task_t2, cfg))
    assert_true(util.contains(info.changed_files, "t2_a.txt"), "post-rebase diff still includes t2_a.txt")
    assert_true(util.contains(info.changed_files, "t2_b.txt"), "post-rebase diff includes t2_b.txt")
    assert_true(not util.contains(info.changed_files, "t1.txt"), "post-rebase diff excludes T1's commit on demand")
    local patch = assert(util.read_file(diff_path))
    assert_true(patch:find("+part-a", 1, true) ~= nil, "t2_a.txt content visible after rebase")
    assert_true(patch:find("+part-b-v2", 1, true) ~= nil, "t2_b.txt rework visible after rebase")

    -- Legacy state test A: collect_diff_and_scope with nil base_sha falls back to HEAD without crashing
    local legacy_info = assert(verify.collect_diff_and_scope(wt2.worktree_dir, util.join_path(tmp, "legacy.patch"), { id = "T2", owns = { "t2_b.txt" } }, cfg))
    assert_true(type(legacy_info.tree) == "string" and #legacy_info.tree >= 40, "nil base_sha produces valid tree")
    assert_eq(legacy_info.base_sha, git.head_sha(wt2.worktree_dir), "nil base_sha falls back to HEAD")

    -- Legacy state test B: finish_and_merge_task with missing base_sha AND missing reviewed_tree does not crash
    local tmp_leg = H.tmpdir("t2-legacy-daemon")
    local ctx_leg, _, clone_leg, wt_leg = make_daemon_fixture(tmp_leg, { owns = { "src/a.lua" } })
    assert_true(util.write_file(util.join_path(wt_leg.worktree_dir, "src/a.lua"), "return 777\n"))
    ctx_leg.st.tasks.T1.base_sha = nil
    ctx_leg.st.tasks.T1.reviewed_tree = nil
    assert_true(state.save(ctx_leg.rdir, ctx_leg.st))

    daemon.finish_and_merge_task(ctx_leg, "T1")
    assert_eq(ctx_leg.st.tasks.T1.status, "done", "legacy task without base_sha/reviewed_tree merges cleanly")
    assert_true(type(ctx_leg.st.tasks.T1.reviewed_tree) == "string" and ctx_leg.st.tasks.T1.reviewed_tree ~= "", "legacy task collected reviewed_tree")
    local merged_content = util.trim(run_sh(clone_leg, "git show " .. ctx_leg.st.branch .. ":src/a.lua"))
    assert_eq(merged_content, "return 777", "legacy task change committed and merged")
  end)

  -- 9. Patch exceeding 1 MiB is truncated and clearly noted in header (while conflict check still scans full diff)
  test("candidate_tree: patch over 1 MiB is truncated with header notice", function()
    local tmp = H.tmpdir("t2-truncate-1mib")
    local cfg = H.make_cfg(tmp)
    local repo, base_sha = H.git_repo(util.join_path(tmp, "repo"))

    -- Generate ~1.2 MiB of lines (20000 * 64 bytes = 1,280,000 bytes > 1,048,576 bytes)
    local row = string.rep("0123456789abcdef", 3) .. "0123456789abcde\n" -- 64 bytes
    local big_chunks = {}
    for i = 1, 20000 do
      big_chunks[i] = row
    end
    assert_true(util.write_file(util.join_path(repo, "big.txt"), table.concat(big_chunks)))

    local diff_path = util.join_path(tmp, "big.patch")
    local info, err = verify.collect_diff_and_scope(repo, diff_path, { id = "T1", owns = { "big.txt" }, base_sha = base_sha }, cfg)
    assert_true(info ~= nil, "collect big diff failed: " .. tostring(err))
    assert_eq(info.truncated, true, "truncated flag is true")
    assert_true(info.raw_diff_bytes > 1024 * 1024, "raw diff exceeded 1 MiB")
    assert_eq(info.has_conflict_markers, false, "clean big file has no conflict markers")

    local patch = assert(util.read_file(diff_path))
    assert_true(#patch <= 1024 * 1024, "written patch capped at <= 1 MiB, got " .. tostring(#patch))

    local lines = util.split_lines(patch)
    assert_true((lines[1] or ""):find("^# base: " .. base_sha .. " tree: " .. info.tree) ~= nil, "line 1 has base and tree")
    assert_true((lines[2] or ""):find("TRUNCATED", 1, true) ~= nil, "header notes truncation")
    assert_true((lines[2] or ""):find(repo, 1, true) ~= nil, "header points reviewer to worktree path")

    -- Verify conflict marker appended past 1 MiB is STILL caught even though saved patch is truncated
    big_chunks[#big_chunks + 1] = LT7 .. " HEAD\nconflict-past-1mib\n" .. GT7 .. " other\n"
    assert_true(util.write_file(util.join_path(repo, "big.txt"), table.concat(big_chunks)))
    local info_bad = assert(verify.collect_diff_and_scope(repo, diff_path, { id = "T1", owns = { "big.txt" }, base_sha = base_sha }, cfg))
    assert_eq(info_bad.truncated, true, "still truncated")
    assert_eq(info_bad.has_conflict_markers, true, "conflict marker past 1 MiB still caught")
  end)
end
