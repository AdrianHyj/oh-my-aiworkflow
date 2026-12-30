-- Git lifecycle helpers: preflight check, local clone, worktree management,
-- diff.patch generation, scope drift detection, conflict markers check,
-- backup ref creation, and safe rebase-before-advance merge.

local util = require("util")
local dag = require("dag")

local M = {}

local function git(cwd, args, opts)
  opts = opts or {}
  local argv = { "git" }
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  return rex.exec(argv, {
    cwd = cwd,
    timeout = opts.timeout or 60,
    env = opts.env,
  })
end

function M.is_repo(dir)
  local r = git(dir, { "rev-parse", "--is-inside-work-tree" })
  return r ~= nil and r.ok and util.trim(r.stdout) == "true"
end

function M.repo_root(dir)
  local r = git(dir, { "rev-parse", "--show-toplevel" })
  if not r or not r.ok then return nil, r and r.stderr or "not a git repo" end
  return util.trim(r.stdout)
end

function M.git_common_dir(dir)
  local r = git(dir, { "rev-parse", "--git-common-dir" })
  if not r or not r.ok then return nil, r and r.stderr or "failed to locate git common dir" end
  local out = util.trim(r.stdout)
  if out:sub(1, 1) ~= "/" then
    return util.normalize_path(util.join_path(dir, out))
  end
  return util.normalize_path(out)
end

function M.head_sha(dir, ref)
  local r = git(dir, { "rev-parse", ref or "HEAD" })
  if not r or not r.ok then return nil, r and r.stderr or "rev-parse failed" end
  return util.trim(r.stdout)
end

function M.detect_base_branch(dir, configured)
  if configured and configured ~= "" then return configured end
  for _, cand in ipairs({ "main", "master", "develop" }) do
    local r = git(dir, { "show-ref", "--verify", "--quiet", "refs/heads/" .. cand })
    if r and r.ok then return cand end
  end
  local hr = git(dir, { "symbolic-ref", "--short", "HEAD" })
  if hr and hr.ok then return util.trim(hr.stdout) end
  return "main"
end

-- Preflight inspection of the original repository (strictly read-only!)
function M.preflight(origin_dir, configured_base)
  if not M.is_repo(origin_dir) then
    return { ok = false, reason = "no_git", message = "Directory is not a git repository: " .. origin_dir }
  end
  local root = M.repo_root(origin_dir)
  local issues = {}
  local base = M.detect_base_branch(root, configured_base)

  local st = git(root, { "status", "--porcelain" })
  local dirty = st and st.ok and util.trim(st.stdout) ~= ""
  if dirty then
    issues[#issues + 1] = { code = "dirty", message = "Origin repo has uncommitted changes (won't enter clone)" }
  end

  -- Check if base branch lags behind its upstream (only if remote ref already exists locally; no fetch)
  local upstream = git(root, { "rev-parse", "--abbrev-ref", base .. "@{upstream}" })
  if upstream and upstream.ok then
    local up_ref = util.trim(upstream.stdout)
    local cnt = git(root, { "rev-list", "--count", base .. ".." .. up_ref })
    if cnt and cnt.ok then
      local behind = tonumber(util.trim(cnt.stdout)) or 0
      if behind > 0 then
        issues[#issues + 1] = {
          code = "behind_remote",
          message = string.format("Base branch '%s' is behind '%s' by %d commit(s)", base, up_ref, behind),
          behind = behind,
        }
      end
    end
  end

  return {
    ok = #issues == 0,
    repo_root = root,
    base_branch = base,
    dirty = dirty,
    issues = issues,
  }
end

function M.clone_local(origin_repo, clone_dir, base_branch, demand_branch)
  if util.file_exists(util.join_path(clone_dir, ".git")) then
    return { reused = true, clone_dir = clone_dir }
  end
  local ok, merr = util.mkdir_p(util.dirname(clone_dir))
  if not ok then return nil, merr end

  local r = git(util.dirname(clone_dir), { "clone", "--no-checkout", origin_repo, clone_dir }, { timeout = 120 })
  if not r or not r.ok then
    return nil, "git clone failed: " .. util.trim((r and r.stderr) or "")
  end
  local cr = git(clone_dir, { "checkout", "-B", demand_branch, "origin/" .. base_branch })
  if not cr or not cr.ok then
    -- Fallback if origin/<base_branch> doesn't exist
    cr = git(clone_dir, { "checkout", "-B", demand_branch, base_branch })
  end
  if not cr or not cr.ok then
    return nil, "git checkout demand branch failed: " .. util.trim((cr and cr.stderr) or "")
  end
  -- Ensure demand branch does NOT track origin/<base_branch> (prevents accidental bare git push)
  git(clone_dir, { "branch", "--unset-upstream", demand_branch })

  -- Propagate local git user identity from origin repo if present (fallback to latest commit author if unset globally)
  local name_r = git(origin_repo, { "config", "--local", "user.name" })
  local email_r = git(origin_repo, { "config", "--local", "user.email" })
  if name_r and name_r.ok and util.trim(name_r.stdout) ~= "" then
    git(clone_dir, { "config", "--local", "user.name", util.trim(name_r.stdout) })
  else
    local eff_n = git(clone_dir, { "config", "user.name" })
    if not eff_n or not eff_n.ok or util.trim(eff_n.stdout) == "" then
      local log_n = git(origin_repo, { "log", "-1", "--format=%an" })
      if log_n and log_n.ok and util.trim(log_n.stdout) ~= "" then
        git(clone_dir, { "config", "--local", "user.name", util.trim(log_n.stdout) })
      end
    end
  end
  if email_r and email_r.ok and util.trim(email_r.stdout) ~= "" then
    git(clone_dir, { "config", "--local", "user.email", util.trim(email_r.stdout) })
  else
    local eff_e = git(clone_dir, { "config", "user.email" })
    if not eff_e or not eff_e.ok or util.trim(eff_e.stdout) == "" then
      local log_e = git(origin_repo, { "log", "-1", "--format=%ae" })
      if log_e and log_e.ok and util.trim(log_e.stdout) ~= "" then
        git(clone_dir, { "config", "--local", "user.email", util.trim(log_e.stdout) })
      end
    end
  end
  return { reused = false, clone_dir = clone_dir, head = M.head_sha(clone_dir) }
end

function M.ensure_worktree(clone_dir, wt_dir, task_branch, demand_branch)
  local ok, merr = util.mkdir_p(util.dirname(wt_dir))
  if not ok then return nil, merr end

  if util.file_exists(util.join_path(wt_dir, ".git")) then
    -- Reuse existing worktree on a fresh task branch from latest demand branch
    local st = git(wt_dir, { "status", "--porcelain" })
    if st and st.ok and util.trim(st.stdout) ~= "" then
      return nil, "worktree is dirty and cannot be reused: " .. wt_dir
    end
    local cr = git(wt_dir, { "checkout", "-B", task_branch, demand_branch })
    if not cr or not cr.ok then
      return nil, "failed to switch reused worktree to " .. task_branch .. ": " .. util.trim((cr and cr.stderr) or "")
    end
    return {
      worktree_dir = wt_dir,
      branch = task_branch,
      base_sha = M.head_sha(wt_dir),
      common_dir = M.git_common_dir(wt_dir),
      reused = true,
    }
  end

  local ar = git(clone_dir, { "worktree", "add", "-B", task_branch, wt_dir, demand_branch })
  if not ar or not ar.ok then
    return nil, "git worktree add failed: " .. util.trim((ar and ar.stderr) or "")
  end
  return {
    worktree_dir = wt_dir,
    branch = task_branch,
    base_sha = M.head_sha(wt_dir),
    common_dir = M.git_common_dir(wt_dir),
    reused = false,
  }
end

function M.changed_files(wt_dir)
  local set = {}
  local out = {}
  local function add_lines(txt)
    for _, line in ipairs(util.split_lines(txt)) do
      local f = util.trim(line)
      if f ~= "" and not set[f] then
        set[f] = true
        out[#out + 1] = f
      end
    end
  end
  local r1 = git(wt_dir, { "diff", "--name-only", "HEAD" })
  if r1 and r1.ok then add_lines(r1.stdout) end
  local r2 = git(wt_dir, { "ls-files", "--others", "--exclude-standard" })
  if r2 and r2.ok then add_lines(r2.stdout) end
  table.sort(out)
  return out
end

function M.generate_diff(wt_dir, out_path, base_ref)
  local args = { "diff", base_ref or "HEAD" }
  local r = git(wt_dir, args)
  if not r or not r.ok then return nil, "git diff failed: " .. util.trim((r and r.stderr) or "") end
  local body = r.stdout
  -- Include untracked files list + content preview so read-only reviewers see new files
  local ur = git(wt_dir, { "ls-files", "--others", "--exclude-standard" })
  if ur and ur.ok and util.trim(ur.stdout) ~= "" then
    local extra = { "\n# === UNTRACKED NEW FILES ===\n" }
    for _, f in ipairs(util.split_lines(ur.stdout)) do
      local tf = util.trim(f)
      if tf ~= "" then
        extra[#extra + 1] = "\n--- /dev/null\n+++ b/" .. tf .. "\n"
        local content = util.read_file(util.join_path(wt_dir, tf))
        if content then
          if #content > 16384 then
            extra[#extra + 1] = content:sub(1, 16384) .. "\n...(truncated)...\n"
          else
            extra[#extra + 1] = content .. "\n"
          end
        end
      end
    end
    body = body .. table.concat(extra)
  end
  local ok, err = util.atomic_write(out_path, body)
  if not ok then return nil, err end
  return body
end

function M.check_scope_drift(changed, owns, lockfile_patterns)
  local outside = {}
  local lockfiles = {}
  for _, f in ipairs(changed or {}) do
    if dag.is_lockfile_path(f, lockfile_patterns) then
      lockfiles[#lockfiles + 1] = f
    end
    local covered = false
    for _, o in ipairs(owns or {}) do
      if dag.paths_overlap(f, o) then
        covered = true
        break
      end
    end
    if not covered then
      outside[#outside + 1] = f
    end
  end
  return {
    ok = #outside == 0,
    outside = outside,
    lockfiles = lockfiles,
  }
end

function M.has_conflict_markers(wt_dir, files)
  local hits = {}
  for _, rel in ipairs(files or {}) do
    local raw = util.read_file(util.join_path(wt_dir, rel))
    if raw then
      for idx, line in ipairs(util.split_lines(raw)) do
        if util.starts_with(line, "<<<<<<< ")
          or line == "======="
          or util.starts_with(line, ">>>>>>> ") then
          hits[#hits + 1] = string.format("%s:%d", rel, idx)
          break
        end
      end
    end
  end
  return #hits > 0, hits
end

function M.commit_all(wt_dir, message)
  local st = git(wt_dir, { "status", "--porcelain" })
  if not st or not st.ok then return nil, "git status failed" end
  if util.trim(st.stdout) == "" then
    return { empty = true, sha = M.head_sha(wt_dir) }
  end
  local changed = M.changed_files(wt_dir)
  local has_markers, hits = M.has_conflict_markers(wt_dir, changed)
  if has_markers then
    return nil, "unresolved conflict markers found: " .. table.concat(hits, ", ")
  end
  local ar = git(wt_dir, { "add", "-A" })
  if not ar or not ar.ok then return nil, "git add failed: " .. util.trim((ar and ar.stderr) or "") end
  local cr = git(wt_dir, { "commit", "-m", message })
  if not cr or not cr.ok then return nil, "git commit failed: " .. util.trim((cr and cr.stderr) or "") end
  return { empty = false, sha = M.head_sha(wt_dir), files = changed }
end

-- Merge a committed task branch back into demand_branch safely:
--   Case 1: demand_branch didn't move since base_sha -> fast-forward directly (no retest needed)
--   Case 2: demand_branch moved & rebase is clean -> return { status = "needs_retest", rebased_sha }
--           Caller MUST run full merged test inside wt_dir BEFORE calling advance_demand_branch!
--   Case 3: demand_branch moved & rebase conflicts -> abort rebase, keep backup ref,
--           return { status = "conflict", files, backup_ref }
function M.prepare_merge(clone_dir, wt_dir, demand_branch, task_branch, task_base_sha, task_id)
  local cur_demand = M.head_sha(clone_dir, demand_branch)
  if not cur_demand then return nil, "cannot resolve demand branch: " .. demand_branch end

  local task_sha = M.head_sha(wt_dir, "HEAD")
  if not task_sha then return nil, "cannot resolve task HEAD" end

  if task_sha == task_base_sha then
    return { status = "empty", demand_sha = cur_demand, task_sha = task_sha }
  end

  if cur_demand == task_base_sha then
    return {
      status = "ready_ff",
      demand_sha = cur_demand,
      task_sha = task_sha,
      needs_retest = false,
    }
  end

  -- Save a backup ref before attempting rebase
  local backup_ref = string.format("refs/aiw-backup/%s-%s", task_id, os.time())
  git(clone_dir, { "update-ref", backup_ref, task_sha })

  local rr = git(wt_dir, { "rebase", demand_branch })
  if rr and rr.ok then
    local new_sha = M.head_sha(wt_dir, "HEAD")
    return {
      status = "needs_retest",
      demand_sha = cur_demand,
      task_sha = new_sha,
      backup_ref = backup_ref,
      needs_retest = true,
    }
  end

  -- Rebase failed (conflict): collect conflicted files, abort clean rebase,
  -- then merge --no-commit --no-ff to leave conflict markers in wt_dir for the coder!
  local cr = git(wt_dir, { "diff", "--name-only", "--diff-filter=U" })
  local conflicts = {}
  if cr and cr.ok then
    for _, l in ipairs(util.split_lines(cr.stdout)) do
      local f = util.trim(l)
      if f ~= "" then conflicts[#conflicts + 1] = f end
    end
  end
  git(wt_dir, { "rebase", "--abort" })

  -- Leave task working tree positioned on demand_branch with conflict markers applied
  git(wt_dir, { "checkout", "-B", task_branch, demand_branch })
  git(wt_dir, { "merge", "--no-commit", "--no-ff", backup_ref })

  local mr = git(wt_dir, { "diff", "--name-only", "--diff-filter=U" })
  if mr and mr.ok and util.trim(mr.stdout) ~= "" then
    conflicts = {}
    for _, l in ipairs(util.split_lines(mr.stdout)) do
      local f = util.trim(l)
      if f ~= "" then conflicts[#conflicts + 1] = f end
    end
  end

  return {
    status = "conflict",
    demand_sha = cur_demand,
    backup_ref = backup_ref,
    conflicts = conflicts,
    detail = util.trim((rr and (rr.stderr ~= "" and rr.stderr or rr.stdout)) or ""),
  }
end

function M.advance_demand_branch(clone_dir, demand_branch, expected_demand_sha, target_sha)
  local cur = M.head_sha(clone_dir, demand_branch)
  if cur ~= expected_demand_sha then
    return nil, string.format("demand branch moved (%s != %s); re-run merge", tostring(cur), tostring(expected_demand_sha))
  end
  -- Verify fast-forward ancestry
  local anc = git(clone_dir, { "merge-base", "--is-ancestor", cur, target_sha })
  if not anc or not anc.ok then
    return nil, "target commit is not a fast-forward descendant of " .. demand_branch
  end
  local mr = git(clone_dir, { "merge", "--ff-only", target_sha })
  if not mr or not mr.ok then
    return nil, "ff merge failed: " .. util.trim((mr and mr.stderr) or "")
  end
  return { merged_sha = M.head_sha(clone_dir, demand_branch) }
end

function M.push_back_to_origin(clone_dir, demand_branch)
  local r = git(clone_dir, { "push", "origin", demand_branch .. ":" .. demand_branch })
  if not r or not r.ok then
    return nil, "push back to origin failed: " .. util.trim((r and r.stderr) or "")
  end
  return true
end

function M.commit_files_in_clone(clone_dir, rel_paths, message)
  local args = { "add" }
  for _, p in ipairs(rel_paths) do args[#args + 1] = p end
  local ar = git(clone_dir, args)
  if not ar or not ar.ok then return nil, "git add failed: " .. util.trim((ar and ar.stderr) or "") end
  local cr = git(clone_dir, { "commit", "-m", message })
  if not cr or not cr.ok then return nil, "git commit failed: " .. util.trim((cr and cr.stderr) or "") end
  return M.head_sha(clone_dir)
end

return M
