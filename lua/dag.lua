-- DAG validation, ownership overlap detection, lockfile guard, ready() scheduler,
-- and Change Request (CR) impact classification.

local util = require("util")

local M = {}

local function norm_own(p)
  local n = util.normalize_path(p)
  n = n:gsub("^%./", ""):gsub("/+$", "")
  return n
end

function M.paths_overlap(a, b)
  local na = norm_own(a)
  local nb = norm_own(b)
  if na == "" or nb == "" then return false end
  if na == nb then return true end
  if util.starts_with(na, nb .. "/") then return true end
  if util.starts_with(nb, na .. "/") then return true end
  return false
end

function M.owns_overlap(list_a, list_b)
  if type(list_a) ~= "table" or #list_a == 0 then return true end
  if type(list_b) ~= "table" or #list_b == 0 then return true end
  for _, a in ipairs(list_a) do
    for _, b in ipairs(list_b) do
      if M.paths_overlap(a, b) then return true, a, b end
    end
  end
  return false
end

function M.is_lockfile_path(path, patterns)
  if type(patterns) ~= "table" then return false end
  local base = util.basename(path)
  local norm = norm_own(path)
  for _, pat in ipairs(patterns) do
    if base == pat or norm == pat or util.ends_with(norm, "/" .. pat) then
      return true
    end
  end
  return false
end

function M.task_touches_lockfile(task, patterns)
  if not task or type(task.owns) ~= "table" then return false end
  for _, p in ipairs(task.owns) do
    if M.is_lockfile_path(p, patterns) then return true end
  end
  return false
end

-- Validate plan contract (Stage 3 gate before dispatch)
function M.validate_plan(plan)
  local errors = {}
  if type(plan) ~= "table" then return false, { "plan must be a JSON object" } end
  if type(plan.tasks) ~= "table" or #plan.tasks == 0 then
    return false, { "plan.tasks must be a non-empty array" }
  end

  local by_id = {}
  for idx, t in ipairs(plan.tasks) do
    if type(t.id) ~= "string" or not t.id:match("^T%d+$") then
      errors[#errors + 1] = string.format("task #%d has invalid id: %s", idx, tostring(t.id))
    elseif by_id[t.id] then
      errors[#errors + 1] = "duplicate task id: " .. t.id
    else
      by_id[t.id] = t
    end
    if type(t.title) ~= "string" or util.trim(t.title) == "" then
      errors[#errors + 1] = tostring(t.id) .. ": missing title"
    end
    if type(t.description) ~= "string" or util.trim(t.description) == "" then
      errors[#errors + 1] = tostring(t.id) .. ": missing description"
    end
    if t.complexity ~= "simple" and t.complexity ~= "complex" then
      errors[#errors + 1] = tostring(t.id) .. ": complexity must be simple or complex"
    end
    if type(t.owns) ~= "table" or #t.owns == 0 then
      errors[#errors + 1] = tostring(t.id) .. ": owns must list at least one file/dir"
    end
    if type(t.test_points) ~= "table" or #t.test_points == 0 then
      errors[#errors + 1] = tostring(t.id) .. ": test_points must be non-empty"
    end
    if type(t.accept_cmd) ~= "string" or util.trim(t.accept_cmd) == "" then
      errors[#errors + 1] = tostring(t.id) .. ": missing accept_cmd"
    end
    if t.depends_on ~= nil and type(t.depends_on) ~= "table" then
      errors[#errors + 1] = tostring(t.id) .. ": depends_on must be an array"
    end
  end

  -- Check unknown dependencies
  for _, t in ipairs(plan.tasks) do
    for _, dep in ipairs(t.depends_on or {}) do
      if dep == t.id then
        errors[#errors + 1] = t.id .. ": cannot depend on itself"
      elseif not by_id[dep] then
        errors[#errors + 1] = t.id .. ": unknown dependency " .. tostring(dep)
      end
    end
  end

  -- Cycle detection (3-color DFS)
  local color = {} -- nil=white, 1=gray, 2=black
  local function dfs(tid)
    color[tid] = 1
    local t = by_id[tid]
    if t then
      for _, dep in ipairs(t.depends_on or {}) do
        if by_id[dep] then
          if color[dep] == 1 then
            errors[#errors + 1] = "cycle detected involving " .. tid .. " -> " .. dep
            return
          elseif not color[dep] then
            dfs(dep)
          end
        end
      end
    end
    color[tid] = 2
  end
  for _, t in ipairs(plan.tasks) do
    if t.id and by_id[t.id] and not color[t.id] then
      dfs(t.id)
    end
  end

  return #errors == 0, errors
end

local function is_active_status(s)
  return s == "dispatched" or s == "working" or s == "verifying"
    or s == "reviewing" or s == "triaging" or s == "arbitrating" or s == "merging"
    or s == "blocked" or s == "conflict" or s == "waiting"
    or s == "awaiting_conductor"
end

function M.is_active_status(s)
  return is_active_status(s)
end

-- Compute tasks eligible to launch right now, respecting:
--   1. freeze_dispatch (CR / spec change stops NEW tasks)
--   2. max_parallel_tasks (counting active + waiting tasks holding a worktree)
--   3. all depends_on merged ("done")
--   4. owns disjoint from all active tasks AND earlier file-blocked pending tasks
--   5. lockfile serialization (a task touching lockfiles runs solo)
function M.ready_tasks(st, cfg)
  if st.freeze_dispatch then return {} end

  local max_par = (cfg.settings and cfg.settings.max_parallel_tasks) or 3
  local lock_pats = (cfg.settings and cfg.settings.lockfile_patterns) or {}

  local active = {}
  local active_lockfile = false
  for _, tid in ipairs(st.task_order or {}) do
    local t = st.tasks[tid]
    if t and is_active_status(t.status) then
      active[#active + 1] = t
      if t.touches_lockfile or M.task_touches_lockfile(t, lock_pats) then
        active_lockfile = true
      end
    end
  end

  local slots = max_par - #active
  if slots <= 0 then return {} end
  if active_lockfile then return {} end

  local ready = {}
  local reserved = {} -- earlier pending tasks waiting only on files, plus chosen ready tasks

  for _, tid in ipairs(st.task_order or {}) do
    local t = st.tasks[tid]
    if t and t.status == "pending" then
      -- Check dependencies
      local deps_ok = true
      for _, dep in ipairs(t.depends_on or {}) do
        local dt = st.tasks[dep]
        if not dt or dt.status ~= "done" then
          deps_ok = false
          break
        end
      end

      if deps_ok then
        -- Check overlap with active tasks
        local overlaps = false
        for _, at in ipairs(active) do
          if M.owns_overlap(t.owns, at.owns) then
            overlaps = true
            break
          end
        end
        -- Check overlap with earlier ready/file-blocked tasks (preserve plan order)
        if not overlaps then
          for _, rt in ipairs(reserved) do
            if M.owns_overlap(t.owns, rt.owns) then
              overlaps = true
              break
            end
          end
        end

        if overlaps then
          -- Reserve its owns so later tasks don't jump ahead on the same files
          reserved[#reserved + 1] = t
        else
          local touches_lock = t.touches_lockfile or M.task_touches_lockfile(t, lock_pats)
          if touches_lock and (#active > 0 or #ready > 0) then
            -- Must wait until solo
            reserved[#reserved + 1] = t
          elseif #ready < slots then
            ready[#ready + 1] = tid
            reserved[#reserved + 1] = t
            if touches_lock then
              -- Solo: don't schedule any more alongside it
              break
            end
          end
        end
      end
    end
  end

  return ready
end

-- Check whether all tasks are terminal ("done" or "skipped")
function M.all_done(st)
  if #(st.task_order or {}) == 0 then return false end
  for _, tid in ipairs(st.task_order) do
    local t = st.tasks[tid]
    if not t or (t.status ~= "done" and t.status ~= "skipped") then
      return false
    end
  end
  return true
end

-- Compute completion breakdown separating genuinely completed ("done") tasks from "skipped" tasks.
function M.completion_stats(st)
  local order = (type(st) == "table" and type(st.task_order) == "table") and st.task_order or {}
  local tasks = (type(st) == "table" and type(st.tasks) == "table") and st.tasks or {}
  local done_ids = {}
  local skipped_ids = {}
  local unfinished_ids = {}
  for _, tid in ipairs(order) do
    local t = tasks[tid]
    if t and t.status == "done" then
      done_ids[#done_ids + 1] = tid
    elseif t and t.status == "skipped" then
      skipped_ids[#skipped_ids + 1] = tid
    else
      unfinished_ids[#unfinished_ids + 1] = tid
    end
  end
  return {
    total = #order,
    done = #done_ids,
    skipped = #skipped_ids,
    unfinished = #unfinished_ids,
    done_ids = done_ids,
    skipped_ids = skipped_ids,
    unfinished_ids = unfinished_ids,
  }
end

-- Parse & validate approved_tasks (comma-separated string or array of task IDs) BEFORE cloning.
-- Returns: approved_set (table<id, true>) and approved_list (ordered array), or nil, err_message.
function M.validate_approved_tasks(st, raw_approved)
  local tasks = (type(st) == "table" and type(st.tasks) == "table") and st.tasks or {}
  local order = (type(st) == "table" and type(st.task_order) == "table") and st.task_order or {}
  if #order == 0 then
    return nil, "no tasks loaded"
  end

  local parsed = {}
  if type(raw_approved) == "string" then
    for tok in raw_approved:gmatch("[^,]+") do
      local trimmed = util.trim(tok)
      if trimmed ~= "" then
        parsed[#parsed + 1] = trimmed
      end
    end
  elseif type(raw_approved) == "table" then
    local count = 0
    for k in pairs(raw_approved) do
      count = count + 1
      if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
        return nil, "approved_tasks must be a comma-separated string or array of task IDs"
      end
    end
    for i = 1, count do
      local v = raw_approved[i]
      if type(v) ~= "string" or util.trim(v) == "" then
        return nil, string.format("approved_tasks[%d] must be a non-empty task ID string", i)
      end
      parsed[#parsed + 1] = util.trim(v)
    end
  else
    return nil, "approved_tasks must be a comma-separated string or array of task IDs"
  end

  if #parsed == 0 then
    return nil, "approved_tasks must not be empty (select at least one task)"
  end

  local approved_set = {}
  local approved_list = {}
  local unknown = {}
  local unknown_seen = {}
  for _, tid in ipairs(parsed) do
    if not tasks[tid] then
      if not unknown_seen[tid] then
        unknown_seen[tid] = true
        unknown[#unknown + 1] = tid
      end
    elseif not approved_set[tid] then
      approved_set[tid] = true
      approved_list[#approved_list + 1] = tid
    end
  end
  if #unknown > 0 then
    return nil, "approved_tasks contains unknown task ID(s): " .. table.concat(unknown, ", ")
  end

  -- Enforce dependency closure: every dependency of an approved task must either
  -- also be in approved_set or already be "done".
  local missing_deps = {}
  for _, tid in ipairs(approved_list) do
    local t = tasks[tid]
    for _, dep in ipairs((t and t.depends_on) or {}) do
      local dt = tasks[dep]
      if not approved_set[dep] and not (dt and dt.status == "done") then
        missing_deps[#missing_deps + 1] = string.format("%s depends on unapproved %s", tid, tostring(dep))
      end
    end
  end
  if #missing_deps > 0 then
    return nil, "approved_tasks dependency closure violated: " .. table.concat(missing_deps, "; ")
  end

  return approved_set, approved_list
end

-- Classify CR (Change Request) impact against current DAG tasks
function M.classify_cr_impact(st, impacted_ids)
  local impacted_set = {}
  for _, id in ipairs(impacted_ids or {}) do
    impacted_set[id] = true
  end
  -- Transitive downstream dependents are also marked for awareness
  local changed = true
  local transitive = {}
  for id in pairs(impacted_set) do transitive[id] = true end
  while changed do
    changed = false
    for _, tid in ipairs(st.task_order or {}) do
      local t = st.tasks[tid]
      if t and not transitive[tid] then
        for _, dep in ipairs(t.depends_on or {}) do
          if transitive[dep] then
            transitive[tid] = true
            changed = true
            break
          end
        end
      end
    end
  end

  local result = {
    completed_affected = {}, -- done -> create follow-up task, don't rewrite history
    active_affected = {},    -- running -> human chooses: let finish or abort/rollback
    pending_affected = {},   -- pending -> update task description / test_points before dispatch
    downstream = {},         -- transitively dependent
  }

  for _, tid in ipairs(st.task_order or {}) do
    local t = st.tasks[tid]
    if t then
      if impacted_set[tid] then
        if t.status == "done" then
          result.completed_affected[#result.completed_affected + 1] = tid
        elseif is_active_status(t.status) then
          result.active_affected[#result.active_affected + 1] = tid
        else
          result.pending_affected[#result.pending_affected + 1] = tid
        end
      elseif transitive[tid] then
        result.downstream[#result.downstream + 1] = tid
      end
    end
  end
  return result
end

return M
