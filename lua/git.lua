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

M.MAX_DIFF_BYTES = 1024 * 1024 -- 1 MiB

local CONFLICT_LT = string.rep("<", 7) .. " "
local CONFLICT_GT = string.rep(">", 7) .. " "

local function parse_nul_list(raw)
  local out = {}
  if type(raw) ~= "string" or raw == "" then return out end
  local pos = 1
  local len = #raw
  while pos <= len do
    local z = raw:find("\0", pos, true)
    if z then
      if z > pos then
        out[#out + 1] = raw:sub(pos, z - 1)
      end
      pos = z + 1
    else
      if pos <= len then
        out[#out + 1] = raw:sub(pos)
      end
      break
    end
  end
  return out
end

local function git_with_index(cwd, index_path, args, opts)
  opts = opts or {}
  local argv = { "env", "GIT_INDEX_FILE=" .. index_path, "git" }
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  return rex.exec(argv, {
    cwd = cwd,
    timeout = opts.timeout or 60,
  })
end

local function truncate_utf8_prefix(s, limit)
  if limit <= 0 then return "" end
  if #s <= limit then return s end
  local cut = limit
  local backed = 0
  while cut > 0 and backed < 3 do
    local b = s:byte(cut + 1)
    if b and b >= 128 and b <= 191 then
      cut = cut - 1
      backed = backed + 1
    else
      break
    end
  end
  return s:sub(1, cut)
end

-- Build a candidate tree object representing the entire current working tree
-- without modifying the real Git index.
function M.candidate_tree(wt_dir, base_sha, index_path, opts)
  opts = opts or {}
  local base_ref = (type(base_sha) == "string" and base_sha ~= "") and base_sha or "HEAD"
  local resolved_base, berr = M.head_sha(wt_dir, base_ref)
  if not resolved_base then
    return nil, "failed to resolve base_sha '" .. tostring(base_ref) .. "': " .. tostring(berr)
  end

  local ir = git(wt_dir, { "--no-optional-locks", "rev-parse", "--git-path", "index" })
  if not ir or not ir.ok then
    return nil, "failed to locate git index: " .. util.trim((ir and ir.stderr) or "")
  end
  local src_index = util.trim(ir.stdout)
  if src_index:sub(1, 1) ~= "/" then
    src_index = util.normalize_path(util.join_path(wt_dir, src_index))
  else
    src_index = util.normalize_path(src_index)
  end

  local idx_path = index_path
  if type(idx_path) ~= "string" or idx_path == "" then
    local base_tmp = (os.getenv("TMPDIR") or "/tmp"):gsub("/+$", "")
    if base_tmp == "" then base_tmp = "/tmp" end
    local mk = rex.exec({ "mktemp", base_tmp .. "/wf-cand-index.XXXXXXXXXX" })
    if not mk or not mk.ok then
      return nil, "mktemp failed for candidate index: " .. util.trim((mk and mk.stderr) or "")
    end
    idx_path = util.trim(mk.stdout)
  else
    local ok_dir, merr = util.mkdir_p(util.dirname(idx_path))
    if not ok_dir then return nil, "failed to prepare candidate index dir: " .. tostring(merr) end
  end

  if util.normalize_path(idx_path) == src_index then
    return nil, "candidate index_path must not equal real git index: " .. tostring(src_index)
  end

  local function cleanup_index()
    pcall(os.remove, idx_path)
    pcall(os.remove, idx_path .. ".lock")
  end

  os.remove(idx_path)
  os.remove(idx_path .. ".lock")
  if util.file_exists(src_index) then
    -- Preserve mtime (-p) so Git's racy-git check still catches same-second,
    -- same-length in-place edits made before copying the index across a second boundary.
    local cp_r = rex.exec({ "cp", "-p", "--", src_index, idx_path })
    if not cp_r or not cp_r.ok then
      cleanup_index()
      return nil, "failed to copy git index: " .. util.trim((cp_r and cp_r.stderr) or "")
    end
  end

  local ar = git_with_index(wt_dir, idx_path, { "add", "-A" }, { timeout = opts.timeout or 120 })
  if not ar or not ar.ok then
    cleanup_index()
    return nil, "candidate git add -A failed: " .. util.trim((ar and ar.stderr) or "")
  end

  local wr = git_with_index(wt_dir, idx_path, { "write-tree" }, { timeout = opts.timeout or 60 })
  cleanup_index()
  if not wr or not wr.ok then
    return nil, "candidate git write-tree failed: " .. util.trim((wr and wr.stderr) or "")
  end
  local tree = util.trim(wr.stdout)
  if tree == "" then
    return nil, "candidate git write-tree returned empty tree"
  end

  if opts.tree_only then
    return {
      base_sha = resolved_base,
      tree = tree,
    }
  end

  local nr = git(wt_dir, { "--no-optional-locks", "diff", "--name-only", "-z", "--no-renames", resolved_base, tree }, { timeout = opts.timeout or 60 })
  if not nr or not nr.ok then
    return nil, "candidate git diff --name-only failed: " .. util.trim((nr and nr.stderr) or "")
  end
  local changed = parse_nul_list(nr.stdout)
  table.sort(changed)

  if opts.files_only then
    return {
      base_sha = resolved_base,
      tree = tree,
      changed_files = changed,
    }
  end

  local dr = git(wt_dir, { "--no-optional-locks", "-c", "core.quotePath=false", "diff", "--no-ext-diff", "--no-textconv", resolved_base, tree }, { timeout = opts.timeout or 120 })
  if not dr or not dr.ok then
    return nil, "candidate git diff failed: " .. util.trim((dr and dr.stderr) or "")
  end

  return {
    base_sha = resolved_base,
    tree = tree,
    changed_files = changed,
    diff = dr.stdout or "",
  }
end

function M.format_candidate_patch(cand, wt_dir, max_bytes)
  max_bytes = tonumber(max_bytes) or M.MAX_DIFF_BYTES
  local base = tostring(cand and cand.base_sha or "")
  local tree = tostring(cand and cand.tree or "")
  local raw = tostring(cand and cand.diff or "")
  local first_line = string.format("# base: %s tree: %s\n", base, tree)
  if (#first_line + #raw) <= max_bytes then
    return first_line .. raw, false
  end
  local header = first_line .. string.format(
    "# TRUNCATED: diff exceeded %d bytes (1 MiB; raw=%d bytes). Inspect full diff in worktree: %s\n",
    max_bytes, #raw, tostring(wt_dir or "")
  )
  local footer = "\n# ... (diff truncated; see worktree for full content)\n"
  local budget = max_bytes - #header - #footer
  if budget < 0 then
    return header:sub(1, max_bytes), true
  end
  local body = truncate_utf8_prefix(raw, budget)
  return header .. body .. footer, true
end

function M.changed_files(wt_dir, base_ref)
  local cand = M.candidate_tree(wt_dir, base_ref or "HEAD", nil, { files_only = true })
  if not cand then return {} end
  return cand.changed_files or {}
end

function M.generate_diff(wt_dir, out_path, base_ref, opts)
  opts = opts or {}
  local cand, cerr
  if opts.candidate then
    cand = opts.candidate
  else
    cand, cerr = M.candidate_tree(wt_dir, base_ref or "HEAD", opts.index_path)
    if not cand then return nil, cerr end
  end
  local body, truncated = M.format_candidate_patch(cand, wt_dir, opts.max_diff_bytes)
  if out_path and out_path ~= "" then
    local ok, err = util.atomic_write(out_path, body)
    if not ok then return nil, err end
  end
  return body, {
    base_sha = cand.base_sha,
    tree = cand.tree,
    changed_files = cand.changed_files,
    raw_diff = cand.diff,
    raw_diff_bytes = #(cand.diff or ""),
    truncated = truncated,
  }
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

-- Scan ONLY added lines in a unified diff for unresolved Git conflict markers
-- (matching 7 '<' + space or 7 '>' + space at start of added line; standalone 7 '=' is ignored).
function M.has_conflict_markers_in_diff(diff_text, filter_files)
  local hits = {}
  if type(diff_text) ~= "string" or diff_text == "" then
    return false, hits
  end
  local allowed = nil
  if type(filter_files) == "table" then
    allowed = {}
    for _, f in ipairs(filter_files) do
      allowed[f] = true
    end
  end

  local cur_file = nil
  local hit_file = {}
  local in_hunk = false
  local old_rem = 0
  local new_rem = 0
  local new_line = 0

  local pos = 1
  local len = #diff_text
  while pos <= len do
    local nl = diff_text:find("\n", pos, true)
    local line
    if nl then
      local line_end = nl - 1
      if line_end >= pos and diff_text:byte(line_end) == 13 then
        line_end = line_end - 1
      end
      line = diff_text:sub(pos, line_end)
      pos = nl + 1
    else
      local line_end = len
      if line_end >= pos and diff_text:byte(line_end) == 13 then
        line_end = line_end - 1
      end
      line = diff_text:sub(pos, line_end)
      pos = len + 1
    end

    if not in_hunk then
      if util.starts_with(line, "diff --git ") then
        cur_file = nil
      elseif util.starts_with(line, "+++ b/") then
        local path = line:sub(7)
        if path:sub(-1) == "\t" then
          path = path:sub(1, -2)
        end
        cur_file = path
      elseif line == "+++ /dev/null" then
        cur_file = nil
      elseif util.starts_with(line, "@@ ") then
        local o_cnt, n_start, n_cnt = line:match("^@@ %-%d+,?(%d*) %+(%d+),?(%d*) @@")
        if n_start then
          old_rem = (o_cnt == "" and 1) or (tonumber(o_cnt) or 0)
          new_rem = (n_cnt == "" and 1) or (tonumber(n_cnt) or 0)
          new_line = tonumber(n_start) or 1
          in_hunk = (old_rem > 0 or new_rem > 0)
        end
      end
    else
      local prefix = line:sub(1, 1)
      if prefix == "+" then
        local content = line:sub(2)
        local key = cur_file or "?"
        if (not allowed or (cur_file and allowed[cur_file]))
          and not hit_file[key]
          and (util.starts_with(content, CONFLICT_LT) or util.starts_with(content, CONFLICT_GT)) then
          hit_file[key] = true
          hits[#hits + 1] = string.format("%s:%d", key, new_line)
        end
        new_line = new_line + 1
        new_rem = new_rem - 1
        if old_rem <= 0 and new_rem <= 0 then in_hunk = false end
      elseif prefix == "-" then
        old_rem = old_rem - 1
        if old_rem <= 0 and new_rem <= 0 then in_hunk = false end
      elseif prefix == " " then
        new_line = new_line + 1
        old_rem = old_rem - 1
        new_rem = new_rem - 1
        if old_rem <= 0 and new_rem <= 0 then in_hunk = false end
      elseif prefix == "\\" then
        -- "\ No newline at end of file" does not consume old/new counts
      else
        in_hunk = false
        if util.starts_with(line, "diff --git ") then
          cur_file = nil
        elseif util.starts_with(line, "+++ b/") then
          local path = line:sub(7)
          if path:sub(-1) == "\t" then
            path = path:sub(1, -2)
          end
          cur_file = path
        end
      end
    end
  end

  return #hits > 0, hits
end

function M.has_conflict_markers(wt_dir, files, base_ref)
  local cand, err = M.candidate_tree(wt_dir, base_ref or "HEAD")
  if not cand then
    return false, {}, err
  end
  return M.has_conflict_markers_in_diff(cand.diff, files)
end

function M.commit_all(wt_dir, message)
  local st = git(wt_dir, { "status", "--porcelain", "-z" })
  if not st or not st.ok then return nil, "git status failed" end
  if st.stdout == "" then
    return { empty = true, sha = M.head_sha(wt_dir) }
  end
  local cand, cerr = M.candidate_tree(wt_dir, "HEAD")
  if not cand then return nil, "candidate tree failed: " .. tostring(cerr) end
  local has_markers, hits = M.has_conflict_markers_in_diff(cand.diff)
  if has_markers then
    return nil, "unresolved conflict markers found: " .. table.concat(hits, ", ")
  end
  local ar = git(wt_dir, { "add", "-A" })
  if not ar or not ar.ok then return nil, "git add failed: " .. util.trim((ar and ar.stderr) or "") end
  local cr = git(wt_dir, { "commit", "-m", message })
  if not cr or not cr.ok then return nil, "git commit failed: " .. util.trim((cr and cr.stderr) or "") end
  return { empty = false, sha = M.head_sha(wt_dir), files = cand.changed_files, tree = cand.tree }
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
  local cr = git(wt_dir, { "diff", "--name-only", "-z", "--diff-filter=U" })
  local conflicts = {}
  if cr and cr.ok then
    conflicts = parse_nul_list(cr.stdout)
  end
  git(wt_dir, { "rebase", "--abort" })

  -- Leave task working tree positioned on demand_branch with conflict markers applied
  git(wt_dir, { "checkout", "-B", task_branch, demand_branch })
  git(wt_dir, { "merge", "--no-commit", "--no-ff", backup_ref })

  local mr = git(wt_dir, { "diff", "--name-only", "-z", "--diff-filter=U" })
  if mr and mr.ok then
    local mlist = parse_nul_list(mr.stdout)
    if #mlist > 0 then
      conflicts = mlist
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
