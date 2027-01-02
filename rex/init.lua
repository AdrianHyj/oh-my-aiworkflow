-- Rex control plane for oh-my-aiworkflow v2.
-- Loaded from ~/.config/rex/init.lua (via dofile/require after install.sh).
-- Provides command-palette actions, exclusive "workflow" key mode, and
-- cross-device rex.ui.input / rex.ui.pick human-in-the-loop prompts.
--
-- Reminder:
--   - rex.ui.* works ONLY inside rex.action run() (NOT inside rex do scripts!)
--   - Actions have a 30s execution limit (excluding human prompt wait time).
--   - Long-running orchestration is launched via `rex.exec.start(..., { detach = true })`.

local script_path = debug.getinfo(1, "S").source
if script_path:sub(1, 1) == "@" then script_path = script_path:sub(2) end
local rex_dir = script_path:match("^(.*)/[^/]+$") or "."
local REPO_ROOT = rex_dir:match("^(.*)/[^/]+$") or rex_dir

-- Add repo lua/ to package.path so control plane reuses core modules cleanly
local lua_glob = REPO_ROOT .. "/lua/?.lua"
if not package.path:find(lua_glob, 1, true) then
  package.path = lua_glob .. ";" .. package.path
end

local config = require("config")
local state = require("state")
local util = require("util")
local dag = require("dag")
local delivery = require("delivery")

local function load_cfg()
  return config.load_models(REPO_ROOT)
end

local function find_rex_bin()
  local local_bin = (os.getenv("HOME") or "") .. "/.local/bin/rex"
  if util.file_exists(local_bin) then return local_bin end
  return "rex"
end

local function run_wf(args_table, detach, log_path, session_id)
  local rex_bin = find_rex_bin()
  local main_lua = util.join_path(REPO_ROOT, "lua", "main.lua")
  local json_args = rex.json.encode(args_table)
  if detach then
    local argv
    if log_path and log_path ~= "" then
      util.mkdir_p(util.dirname(log_path))
      if session_id and session_id ~= "" then
        argv = {
          "sh", "-c",
          'exec "$1" do -s "$2" "$3" --args "$4" >> "$5" 2>&1',
          "wf-daemon",
          rex_bin, session_id, main_lua, json_args, log_path,
        }
      else
        argv = {
          "sh", "-c",
          'exec "$1" do "$2" --args "$3" >> "$4" 2>&1',
          "wf-daemon",
          rex_bin, main_lua, json_args, log_path,
        }
      end
    else
      if session_id and session_id ~= "" then
        argv = { rex_bin, "do", "-s", session_id, main_lua, "--args", json_args }
      else
        argv = { rex_bin, "do", main_lua, "--args", json_args }
      end
    end
    local h, err = rex.exec.start(argv, { detach = true })
    if not h then error("failed to start workflow command: " .. tostring(err), 0) end
    return { started = true, pid = h.pid, log_path = log_path }
  end
  local r, err = rex.exec({ rex_bin, "do", main_lua, "--args", json_args }, { timeout = 25 })
  if not r then error("failed to run workflow command: " .. tostring(err), 0) end
  if not r.ok then error(util.trim(r.stderr ~= "" and r.stderr or r.stdout), 0) end
  local out = util.trim(r.stdout)
  if out ~= "" then
    local decoded = rex.json.decode(out)
    if decoded ~= nil then return decoded end
    return { output = out }
  end
  return { ok = true }
end

local function run_display_title(st)
  if st and st.work and st.work ~= "" and st.project and st.project ~= "" then
    return tostring(st.work) .. " · " .. tostring(st.project)
  end
  return tostring((st and st.run_id) or "")
end

local function pick_run(cfg, title, opts)
  opts = opts or {}
  local active_only = (opts.active_only ~= false)
  local runs = state.list_runs(cfg, { active_only = active_only })
  if #runs == 0 then
    if active_only then
      error("当前没有进行中的工作流任务（已完成任务无需处理，如需清理日志请选 Cleanup Completed Run）", 0)
    end
    error("no workflow runs found", 0)
  end
  local items = {}
  for _, entry in ipairs(runs) do
    local st = entry.state
    local detail = st.waiting_human and ("WAITING: " .. tostring(st.waiting_kind)) or st.stage
    items[#items + 1] = {
      id = entry.rdir,
      title = run_display_title(st),
      subtitle = (st.branch or "") .. " · " .. (st.clone_dir or st.origin_repo or ""),
      detail = detail,
      icon = st.waiting_human and "tag" or "branch",
    }
  end
  local chosen, why = rex.ui.pick{
    title = title or "Select active workflow run",
    placeholder = "Filter active runs…",
    items = items,
  }
  if not chosen then return nil, why end
  return chosen
end

local function profile_items(cfg)
  local items = {}
  for _, name in ipairs(util.keys(cfg.profiles or {})) do
    local p = cfg.profiles[name]
    items[#items + 1] = {
      id = name,
      title = name,
      subtitle = string.format("%s · %s%s", p.tool, p.model, p.effort and (" (" .. p.effort .. ")") or ""),
      icon = "gear",
    }
  end
  return items
end

local function url_decode(s)
  return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

local function resolve_block_pwd(ctx)
  if not ctx or not ctx.block_id then return nil end
  local ok, res = pcall(function()
    return rex.block.call("com.superlogical.terminal", "pwd", { block_id = ctx.block_id })
  end)
  if not ok or type(res) ~= "table" or type(res.pwd) ~= "string" or res.pwd == "" then
    return nil
  end
  local p = res.pwd
  if p:sub(1, 7) == "file://" then
    p = p:gsub("^file://[^/]*", "")
    p = url_decode(p)
  end
  return util.normalize_path(p)
end

local function is_git_dir(dir)
  if type(dir) ~= "string" or dir == "" then return false end
  return util.file_exists(util.join_path(dir, ".git"))
end

local function scan_git_repos(cfg)
  local roots = (cfg.settings and cfg.settings.scan_roots) or { "~/Documents" }
  local seen = {}
  local repos = {}
  for _, root_raw in ipairs(roots) do
    local root = util.expand_home(root_raw)
    local r = rex.exec({
      "find", root,
      "-maxdepth", "3",
      "-name", ".git",
      "-not", "-path", "*/.worktrees/*",
      "-not", "-path", "*/node_modules/*",
    }, { timeout = 5 })
    if r and r.ok then
      for _, line in ipairs(util.split_lines(r.stdout)) do
        local g = util.trim(line)
        if g ~= "" then
          local repo = util.dirname(g)
          local base = util.basename(repo)
          if repo ~= "" and not seen[repo] and base:sub(1, 1) ~= "." then
            seen[repo] = true
            repos[#repos + 1] = repo
          end
        end
      end
    end
  end
  table.sort(repos, function(a, b)
    return util.basename(a):lower() < util.basename(b):lower()
  end)
  return repos
end

local function pick_repo_or_dir(cfg, ctx, args)
  local default_pwd = nil
  if args.cwd and util.trim(args.cwd) ~= "" then
    default_pwd = util.normalize_path(util.expand_home(util.trim(args.cwd)))
  else
    default_pwd = resolve_block_pwd(ctx)
  end

  local items = {}
  local seen = {}
  if default_pwd and default_pwd ~= "" then
    seen[default_pwd] = true
    local git_here = is_git_dir(default_pwd)
    items[#items + 1] = {
      id = default_pwd,
      title = util.basename(default_pwd) .. "  (default)",
      subtitle = default_pwd,
      detail = git_here and "current · git" or "current · discuss only",
      icon = git_here and "branch" or "document",
    }
  end

  items[#items + 1] = {
    id = "__empty__",
    title = "Empty workspace (no directory · discuss only)",
    subtitle = "Creates a blank folder under ~/.aiworkflow/_scratch/<topic>",
    detail = "empty · discuss",
    icon = "plus",
  }

  for _, repo in ipairs(scan_git_repos(cfg)) do
    if not seen[repo] then
      seen[repo] = true
      items[#items + 1] = {
        id = repo,
        title = util.basename(repo),
        subtitle = repo,
        detail = "git",
        icon = "branch",
      }
    end
  end

  -- Always require explicit Enter to confirm (never auto-skip!), allow typing any custom path.
  local picked = rex.ui.pick{
    title = "Select project or directory (Enter = confirm default)",
    placeholder = "Filter git repos or type any path (non-git = discuss only)…",
    items = items,
    allow_other = true,
  }
  if not picked then return nil end
  if type(picked) == "table" then picked = picked.text end
  picked = util.trim(picked or "")
  if picked == "" or picked == "__empty__" then return "__empty__" end
  return util.normalize_path(util.expand_home(picked))
end

-- ---------- Actions ----------

local function do_wf_new(ctx, args)
  local cfg, cerr = load_cfg()
  if not cfg then error(cerr, 0) end

  local repo = args.repo
  if not repo or util.trim(repo) == "" then
    repo = pick_repo_or_dir(cfg, ctx, args)
  elseif util.trim(repo) ~= "__empty__" then
    repo = util.normalize_path(util.expand_home(util.trim(repo)))
  end
  if not repo or repo == "" then return end

  local create_dir = false
  local is_empty = (repo == "__empty__")
  if not is_empty then
    local dchk = rex.exec({ "test", "-d", repo })
    if not dchk or not dchk.ok then
      local confirm = rex.ui.pick{
        title = "Directory does not exist: " .. repo,
        items = {
          { id = "create", title = "Create empty directory & start discussion", icon = "plus" },
          { id = "cancel", title = "Cancel", icon = "clock" },
        },
      }
      if confirm ~= "create" then return end
      create_dir = true
    end
  end

  local git_mode = (not is_empty) and (not create_dir) and is_git_dir(repo)

  local work_raw = args.work or rex.ui.input{
    title = git_mode and "Work name (Chinese or English)" or "Discussion topic (Chinese or English)",
    placeholder = git_mode and "e.g. 日报优化 or add-export" or "e.g. 架构设计 or auth-design",
  }
  if not work_raw or util.trim(work_raw) == "" then return end
  local work = util.slugify(work_raw)
  if work == "" then
    error("invalid work name: please include letters, numbers, or Chinese characters", 0)
  end

  -- Skip Step 3 (goal summary) & Step 4 (agent picker) by default:
  -- enter the discussion TUI immediately using cfg.roles.discuss.profile (claude_opus).
  local goal = args.goal or ""
  local discuss_profile = args.discuss_profile

  local res = run_wf({
    cmd = "new",
    repo_root = REPO_ROOT,
    repo = repo,
    work = util.trim(work),
    goal = util.trim(goal),
    as_is = args.as_is == true,
    create_dir = create_dir,
    discuss_profile = discuss_profile,
    caller_session_id = ctx and ctx.session_id or nil,
  }, false)

  if res and res.session_id and ctx and (ctx.origin == "palette" or ctx.origin == "key") then
    pcall(function() rex.client.queue("session.select", { session_id = res.session_id }) end)
  end
  return res
end

local function do_wf_status(ctx, _args)
  local cfg, cerr = load_cfg()
  if not cfg then error(cerr, 0) end
  local rdir = pick_run(cfg, "Active Workflow Runs (Enter to restore/jump)")
  if not rdir then return end
  local res = run_wf({
    cmd = "reopen",
    repo_root = REPO_ROOT,
    run_dir = rdir,
    focus = true,
  }, false)
  if res and res.session_id and ctx and (ctx.origin == "palette" or ctx.origin == "key") then
    pcall(function() rex.client.queue("session.select", { session_id = res.session_id }) end)
  end
  return res
end

local function do_wf_board(ctx, args)
  local cfg, cerr = load_cfg()
  if not cfg then error(cerr, 0) end
  local rdir = (args and args.run_dir) or pick_run(cfg, "Select active run to open Progress Board")
  if not rdir then return end
  local res = run_wf({
    cmd = "board",
    repo_root = REPO_ROOT,
    run_dir = rdir,
    open = true,
    focus = true,
  }, false)
  if res and res.session_id and ctx and (ctx.origin == "palette" or ctx.origin == "key") then
    pcall(function() rex.client.queue("session.select", { session_id = res.session_id }) end)
  end
  return res
end

local function do_wf_review_plan(_ctx, args)
  local cfg, cerr = load_cfg()
  if not cfg then error(cerr, 0) end
  local rdir = (args and args.run_dir) or pick_run(cfg, "Select run for independent Plan & Complexity Review")
  if not rdir then return end
  local st = state.load(rdir)
  local rlog = util.join_path(rdir, "logs", "review-plan-action.log")
  return run_wf({
    cmd = "review-plan",
    repo_root = REPO_ROOT,
    run_dir = rdir,
    notify_conductor = true,
  }, true, rlog, st and st.session_id or nil)
end

local function do_wf_approve_plan(ctx, args)
  local cfg, cerr = load_cfg()
  if not cfg then error(cerr, 0) end
  local rdir = args.run_dir or pick_run(cfg, "Select run to approve plan")
  if not rdir then return end

  local st = state.load(rdir)
  if not st then error("cannot load state", 0) end
  if #(st.task_order or {}) == 0 then
    -- Auto-load 02-plan.json or plan.json from run_dir if already generated during Discuss!
    local c1 = util.join_path(rdir, "02-plan.json")
    local c2 = util.join_path(rdir, "plan.json")
    local auto_plan = util.file_exists(c1) and c1 or (util.file_exists(c2) and c2 or nil)
    if auto_plan then
      run_wf({
        cmd = "load-plan",
        repo_root = REPO_ROOT,
        run_dir = rdir,
        plan_path = auto_plan,
      }, false)
      st = state.load(rdir)
    end
  end
  if not st or #(st.task_order or {}) == 0 then
    error("no tasks loaded yet; generate 02-plan.json (or run wf load-plan) first", 0)
  end

  if (cfg.settings and cfg.settings.require_plan_review ~= false) and type(st.plan_review) ~= "table" then
    local rev_prof = (st.overrides and st.overrides.plan_review) or (cfg.roles.plan_review and cfg.roles.plan_review.profile) or "claude_fable"
    local gate_choice = rex.ui.pick{
      title = "该方案尚未执行开工前独立评审 (plan_review)，如何处理？",
      items = {
        {
          id = "review_first",
          title = "先运行独立零记忆方案与难度评审 (" .. tostring(rev_prof) .. ")",
          subtitle = "评审完成后自动通知 Discuss 指挥向你汇总汇报，再决定是否开工",
          icon = "star",
        },
        {
          id = "skip_review",
          title = "跳过评审，直接勾选任务批准开工",
          icon = "branch",
        },
      },
    }
    if not gate_choice then return end
    if gate_choice == "review_first" then
      return do_wf_review_plan(ctx, { run_dir = rdir })
    end
  end

  local items = {}
  for _, tid in ipairs(st.task_order) do
    local t = st.tasks[tid]
    items[#items + 1] = {
      id = tid,
      title = string.format("%s · %s", tid, t.title or ""),
      subtitle = string.format("%s | deps=%s | owns=%s", t.complexity or "-", table.concat(t.depends_on or {}, ","), table.concat(t.owns or {}, ",")),
      detail = t.status,
      selected = true,
    }
  end
  local picked = rex.ui.pick{
    title = "Confirm tasks to dispatch (Cmd+Return)",
    multiple = true,
    confirm = "Approve & Dispatch",
    items = items,
  }
  if not picked then return end

  run_wf({
    cmd = "approve-plan",
    repo_root = REPO_ROOT,
    run_dir = rdir,
    approved_tasks = picked,
  }, false)

  local dlog = util.join_path(rdir, "daemon.log")
  return run_wf({
    cmd = "daemon",
    repo_root = REPO_ROOT,
    run_dir = rdir,
  }, true, dlog, st.session_id)
end

local function do_wf_override(_ctx, args)
  local cfg, cerr = load_cfg()
  if not cfg then error(cerr, 0) end
  local rdir = args.run_dir or pick_run(cfg, "Select run to override role model")
  if not rdir then return end

  local st = state.load(rdir)
  local role = args.role
  if not role then
    local cur_cond = (st and st.overrides and st.overrides.discuss) or (cfg.roles.discuss and cfg.roles.discuss.profile) or "claude_opus"
    local cur_arb = (st and st.overrides and st.overrides.plan_review) or (cfg.roles.plan_review and cfg.roles.plan_review.profile) or "claude_fable"
    local ritems = {
      {
        id = "conductor",
        title = "conductor (指挥 · 全套移交)",
        subtitle = "统一接管 讨论 + 分拆 + 审查裁决 + 汇总，打包交接记忆/文档并接管在跑任务 (当前: " .. cur_cond .. ")",
        icon = "star",
      },
      {
        id = "arbiter",
        title = "arbiter (独立总审 · 双任务统一切换)",
        subtitle = "统一切换 任务①开工前方案与难度评审 + 任务②超3次审查防扩散仲裁与收敛重定 (当前: " .. cur_arb .. ")",
        icon = "star",
      },
    }
    for _, rname in ipairs(util.keys(cfg.roles)) do
      local r = cfg.roles[rname]
      local eff = (st and st.overrides and st.overrides[rname]) or r.profile
      ritems[#ritems + 1] = {
        id = rname,
        title = rname,
        subtitle = (r.label or "") .. " (current: " .. eff .. ")",
        icon = "tag",
      }
    end
    role = rex.ui.pick{ title = "Pick role to override", items = ritems }
    if not role then return end
  end

  local profile = args.profile
  if not profile then
    local items
    if role == "conductor" or role == "discuss" then
      -- Put discuss fallback chain (starting with agy_carbon!) at the top for 1-Enter handover
      items = {}
      local seen = {}
      local cur = (st and st.overrides and st.overrides.discuss) or (cfg.roles.discuss and cfg.roles.discuss.profile)
      for idx, fb in ipairs((cfg.roles.discuss and cfg.roles.discuss.fallback) or {}) do
        local p = cfg.profiles[fb]
        if p and not seen[fb] then
          seen[fb] = true
          items[#items + 1] = {
            id = fb,
            title = fb,
            subtitle = string.format("%s · %s%s", p.tool, p.model, p.effort and (" (" .. p.effort .. ")") or ""),
            detail = (fb == cur) and "current" or ((idx == 1) and "backup #1" or "backup"),
            icon = (idx == 1) and "star" or "gear",
          }
        end
      end
      for _, name in ipairs(util.keys(cfg.profiles or {})) do
        if not seen[name] then
          seen[name] = true
          local p = cfg.profiles[name]
          items[#items + 1] = {
            id = name,
            title = name,
            subtitle = string.format("%s · %s%s", p.tool, p.model, p.effort and (" (" .. p.effort .. ")") or ""),
            detail = (name == cur) and "current" or nil,
            icon = "gear",
          }
        end
      end
    else
      items = profile_items(cfg)
    end
    profile = rex.ui.pick{
      title = "Pick profile for role: " .. role,
      items = items,
    }
    if not profile then return end
  end

  local force = false
  if st and st.conductor_paused and (role == "conductor" or role == "discuss" or role == "plan" or role == "triage" or role == "summary") then
    local locked_name = tostring(st.conductor_profile_locked or (st.overrides and st.overrides.discuss) or "conductor")
    local confirm = rex.ui.pick{
      title = string.format("指挥 (%s) 当前处于暂停锁定 (%s)，确认移交给 %s？", locked_name, tostring(st.waiting_reason or "conductor_paused"), profile),
      items = {
        {
          id = "force",
          title = "解锁并移交指挥权给 " .. profile,
          subtitle = "基于磁盘已保存的 Spec / Plan / state.json / 子任务日志完整交接",
          icon = "star",
        },
        {
          id = "cancel",
          title = "取消（保持原指挥锁定）",
          icon = "clock",
        },
      },
    }
    if confirm ~= "force" then
      return { ok = true, cancelled = true }
    end
    force = true
  end

  return run_wf({
    cmd = "override",
    repo_root = REPO_ROOT,
    run_dir = rdir,
    role = role,
    profile = profile,
    force = force,
  }, false)
end

local function do_wf_resolve_gate(_ctx, args)
  local cfg, cerr = load_cfg()
  if not cfg then error(cerr, 0) end
  local rdir = args.run_dir or pick_run(cfg, "Select waiting run")
  if not rdir then return end
  local st = state.load(rdir)
  if not st then error("cannot load state", 0) end

  local items
  if st.conductor_paused then
    -- Conductor quota lock active: do NOT offer conductor switch; highlight Resume Conductor first!
    items = {
      { id = "resume_conductor", title = "Resume Conductor (quota recovered)", subtitle = "Write consolidated worker report & process queued subtasks", icon = "star" },
      { id = "abort", title = "Abort run", icon = "clock" },
    }
  elseif st.waiting_kind == "budget" then
    items = {
      { id = "extend_budget", title = "Extend budget (+1x invocations & active runtime)", subtitle = "Add another full quota and continue the blocked step", icon = "star" },
      { id = "abort", title = "Abort run", icon = "clock" },
    }
  elseif st.waiting_kind == "acceptance_failed" then
    if delivery.is_branch_error_acceptance(st) or not delivery.gate_allows_action(st, "accept") then
      items = {
        { id = "retry", title = "Retry acceptance after fixing clone branch/worktree", subtitle = "Ensure clone is on demand branch without dirty non-docs files, then re-run", icon = "terminal" },
        { id = "abort", title = "Abort run", icon = "clock" },
      }
    else
      items = {
        { id = "retry", title = "Retry full acceptance test", subtitle = "Re-run project.toml test_cmd and config check", icon = "terminal" },
        { id = "accept", title = "Accept failure & continue delivery", subtitle = "Record acceptance in state & summary, then proceed", icon = "star" },
        { id = "abort", title = "Abort run", icon = "clock" },
      }
    end
  elseif st.waiting_kind == "summary_failed" then
    items = {
      { id = "retry", title = "Retry summary generation & archive", subtitle = "Re-run summary agent and commit 03-summary.md", icon = "terminal" },
      { id = "accept", title = "Accept missing summary & continue delivery", subtitle = "Record exception in state and allow delivery without summary", icon = "star" },
      { id = "abort", title = "Abort run", icon = "clock" },
    }
  elseif st.waiting_kind == "partial_delivery" then
    items = {
      { id = "retry", title = "Retry skipped tasks", subtitle = "Re-queue skipped tasks as pending and resume execution", icon = "terminal" },
      { id = "accept", title = "Accept partial delivery & continue", subtitle = "Confirm skipped tasks and proceed to acceptance/push-back", icon = "star" },
      { id = "abort", title = "Abort run", icon = "clock" },
    }
  elseif st.waiting_kind == "nothing_delivered" then
    items = {
      { id = "retry", title = "Retry skipped tasks", subtitle = "Re-queue skipped tasks as pending and resume execution", icon = "terminal" },
      { id = "abort", title = "Abort run (0 tasks completed; accept unavailable)", icon = "clock" },
    }
  elseif st.waiting_kind == "delivery_blocked" then
    items = {
      { id = "retry", title = "Re-run acceptance & summary", subtitle = "Re-verify demand branch changes before delivery", icon = "terminal" },
      { id = "abort", title = "Abort run", icon = "clock" },
    }
  else
    items = {
      { id = "retry", title = "Retry headless (resume/fresh)", icon = "terminal" },
      { id = "escalate", title = "Escalate to interactive TUI pane", icon = "person" },
      { id = "fallback", title = "Switch worker profile / use fallback", icon = "gear" },
      { id = "skip", title = "Skip waiting task & continue", icon = "tag" },
      { id = "unfreeze", title = "Unfreeze / Resume dispatch", icon = "branch" },
      { id = "extend_budget", title = "Extend budget (+1x invocations & active runtime)", subtitle = "Add another full quota and resume blocked step", icon = "plus" },
      { id = "pause", title = "Pause run (manual freeze · allows model switch)", subtitle = "Hold new dispatches without locking conductor handover", icon = "clock" },
      { id = "pause_conductor", title = "Pause: Conductor Quota Exhausted (locks conductor switch)", subtitle = "Stop new dispatches, let active workers finish & lock conductor switch", icon = "clock" },
      { id = "abort", title = "Abort run", icon = "clock" },
    }
  end

  local choice = rex.ui.pick{
    title = string.format("[%s] %s", tostring(st.waiting_kind or "gate"), tostring(st.waiting_reason or "Choose action")),
    items = items,
  }
  if not choice then return end

  if choice == "fallback" then
    local prof = rex.ui.pick{
      title = "Pick replacement profile",
      items = profile_items(cfg),
    }
    if not prof then return end
    return run_wf({
      cmd = "resolve",
      repo_root = REPO_ROOT,
      run_dir = rdir,
      action = "fallback",
      profile = prof,
    }, false)
  end

  return run_wf({
    cmd = "resolve",
    repo_root = REPO_ROOT,
    run_dir = rdir,
    action = choice,
  }, false)
end

local function do_wf_cr(_ctx, args)
  local cfg, cerr = load_cfg()
  if not cfg then error(cerr, 0) end
  local rdir = args.run_dir or pick_run(cfg, "Select run for Change Request")
  if not rdir then return end
  local reason = rex.ui.input{
    title = "Describe requirement change",
    placeholder = "What changed and why?",
  }
  if not reason or util.trim(reason) == "" then return end
  local impacted = rex.ui.input{
    title = "Impacted task IDs (comma-separated, optional)",
    placeholder = "e.g. T2,T3",
  }
  return run_wf({
    cmd = "cr",
    repo_root = REPO_ROOT,
    run_dir = rdir,
    reason = util.trim(reason),
    impacted = impacted or "",
  }, false)
end

local function do_wf_resume_daemon(_ctx, args)
  local cfg, cerr = load_cfg()
  if not cfg then error(cerr, 0) end
  local rdir = args.run_dir or pick_run(cfg, "Select active run to resume daemon")
  if not rdir then return end
  local reopened = run_wf({
    cmd = "reopen",
    repo_root = REPO_ROOT,
    run_dir = rdir,
    ensure_daemon = false,
    focus = true,
  }, false)
  local sid = (reopened and reopened.session_id) or nil
  local dlog = util.join_path(rdir, "daemon.log")
  return run_wf({
    cmd = "daemon",
    repo_root = REPO_ROOT,
    run_dir = rdir,
  }, true, dlog, sid)
end

local function prompt_cleanup_for_run(rdir, st, title)
  local choice = rex.ui.pick{
    title = title or string.format("Clean up completed run %s?", tostring(st and st.run_id or rdir)),
    items = {
      { id = "all", title = "Delete clone + worktrees + cache logs", subtitle = "Removes ~/aiw/... and ~/.aiworkflow/... (keeps origin repo & branch)", icon = "tag" },
      { id = "clone", title = "Delete clone + worktrees only (keep cache logs)", subtitle = "Frees code disk space; retains state & audit logs", icon = "document" },
      { id = "keep", title = "Keep everything for now", icon = "clock" },
    },
  }
  if not choice or choice == "keep" then
    return { ok = true, cleaned = false }
  end
  return run_wf({
    cmd = "cleanup",
    repo_root = REPO_ROOT,
    run_dir = rdir,
    mode = choice,
  }, false)
end

local function do_wf_push_back(_ctx, args)
  local cfg, cerr = load_cfg()
  if not cfg then error(cerr, 0) end
  local rdir = args.run_dir
  if not rdir then
    local pushable = delivery.list_pushable_runs(cfg)
    if #pushable == 0 then
      error("no deliverable runs ready to push back", 0)
    end
    local items = {}
    for _, entry in ipairs(pushable) do
      local st = entry.state
      local stats = entry.stats or {}
      local prog = (stats.skipped or 0) > 0
        and string.format("%d/%d done, %d skipped", stats.done or 0, stats.total or 0, stats.skipped or 0)
        or string.format("%d/%d done", stats.done or 0, stats.total or 0)
      items[#items + 1] = {
        id = entry.rdir,
        title = st.run_id,
        subtitle = (st.branch or "") .. " · " .. (st.clone_dir or ""),
        detail = prog,
        icon = "branch",
      }
    end
    rdir = rex.ui.pick{
      title = "Select deliverable run to push back",
      placeholder = "Filter deliverable runs…",
      items = items,
    }
  end
  if not rdir then return end
  local pushed = run_wf({
    cmd = "push-back",
    repo_root = REPO_ROOT,
    run_dir = rdir,
    skip_prompt = true,
  }, false)
  local st = state.load(rdir)
  local cleanup_res = prompt_cleanup_for_run(
    rdir,
    st,
    string.format("Pushed %s to origin — clean up files?", tostring(pushed and pushed.branch or (st and st.branch) or "branch"))
  )
  return { push = pushed, cleanup = cleanup_res }
end

local function do_wf_cleanup(_ctx, args)
  local cfg, cerr = load_cfg()
  if not cfg then error(cerr, 0) end
  local rdir = args.run_dir
  if not rdir then
    local runs = state.list_runs(cfg)
    local items = {}
    for _, entry in ipairs(runs) do
      local st = entry.state
      if st.stage == "done" or st.stage == "aborted" then
        items[#items + 1] = {
          id = entry.rdir,
          title = run_display_title(st),
          subtitle = (st.branch or "(discuss-only)") .. " · " .. (st.clone_dir or "(no clone)"),
          detail = st.stage,
          icon = "branch",
        }
      end
    end
    if #items == 0 then
      error("no completed or aborted v2 runs to clean up", 0)
    end
    rdir = rex.ui.pick{
      title = "Select completed run to clean up",
      placeholder = "Filter completed runs…",
      items = items,
    }
  end
  if not rdir then return end
  local st = state.load(rdir)
  if not st then error("cannot load state", 0) end
  return prompt_cleanup_for_run(rdir, st)
end

local function do_wf_discard(_ctx, args)
  local cfg, cerr = load_cfg()
  if not cfg then error(cerr, 0) end
  local rdir = args.run_dir or pick_run(cfg, "Select run to ABORT & DISCARD")
  if not rdir then return end
  local st = state.load(rdir)
  if not st then error("cannot load state", 0) end

  -- Safety: put Cancel FIRST so accidental Enter never deletes a run!
  local confirm = rex.ui.pick{
    title = string.format("Discard %s? Unpushed changes will be deleted", st.run_id),
    items = {
      { id = "cancel", title = "Cancel (keep run)", icon = "clock" },
      { id = "discard_all", title = "Abort, delete ~/aiw & ~/.aiworkflow dirs, and close workspace", subtitle = "Original repository is untouched", icon = "tag" },
      { id = "discard_keep_session", title = "Abort & delete files only (keep workspace open)", icon = "document" },
    },
  }
  if not confirm or confirm == "cancel" then
    return { ok = true, cancelled = true }
  end
  return run_wf({
    cmd = "discard",
    repo_root = REPO_ROOT,
    run_dir = rdir,
    close_session = (confirm == "discard_all"),
  }, false)
end

local function do_wf_gate_alert(ctx, args)
  local cfg, cerr = load_cfg()
  if not cfg then error(cerr, 0) end
  local rdir = args and args.run_dir
  if not rdir or util.trim(rdir) == "" then error("missing run_dir", 0) end
  local st = state.load(rdir)
  if not st then return { ok = false, reason = "no_state" } end

  local title
  local items = {}
  if st.conductor_paused then
    title = string.format("⏸ %s · 指挥模型额度耗尽（已安全软停机）", tostring(st.run_id))
    items[#items + 1] = {
      id = "resume_conductor",
      title = "额度已恢复 → 立即恢复指挥并继续推进",
      subtitle = tostring(st.freeze_reason or ""),
      icon = "star",
    }
    items[#items + 1] = {
      id = "jump",
      title = "跳转到该项目工作区查看进度看板",
      icon = "terminal",
    }
    items[#items + 1] = {
      id = "later",
      title = "稍后处理（保持当前保护现场）",
      icon = "clock",
    }
  elseif st.stage == "done" then
    local stats = dag.completion_stats(st)
    if stats.skipped > 0 then
      title = string.format(
        "✓ %s · 部分交付已完成并推回原仓库 (%s，完成 %d/%d，跳过 %d: %s)",
        tostring(st.run_id), tostring(st.branch or "-"),
        stats.done, stats.total, stats.skipped, table.concat(stats.skipped_ids, ", ")
      )
    else
      title = string.format("✓ %s · 已全部完成并推回原仓库 (%s)", tostring(st.run_id), tostring(st.branch or "-"))
    end
    items[#items + 1] = { id = "cleanup", title = "清理临时工作目录 (~/aiw / ~/.aiworkflow)…", icon = "tag" }
    items[#items + 1] = { id = "jump", title = "跳转到该项目工作区", icon = "terminal" }
    items[#items + 1] = { id = "later", title = "知道了（保留现场）", icon = "clock" }
  elseif st.waiting_kind == "budget" then
    title = string.format("⚠ %s · 运行预算已达上限: %s", tostring(st.run_id), tostring(st.waiting_reason or "budget exceeded"))
    items[#items + 1] = {
      id = "extend_budget",
      title = "追加一份运行预算（次数与活跃时长各 +1x）并继续当前步骤",
      subtitle = "不退回写码，直接继续被拦下的阶段",
      icon = "star",
    }
    items[#items + 1] = {
      id = "resolve_gate",
      title = "打开完整闸门菜单（追加预算 / 终止）…",
      icon = "gear",
    }
    items[#items + 1] = { id = "jump", title = "跳转到该项目工作区查看现场", icon = "terminal" }
    items[#items + 1] = { id = "later", title = "稍后处理", icon = "clock" }
  elseif st.waiting_kind == "acceptance_failed" or st.waiting_kind == "summary_failed" or st.waiting_kind == "partial_delivery" or st.waiting_kind == "nothing_delivered" or st.waiting_kind == "delivery_blocked" then
    title = string.format("⚠ %s · 交付把关暂停 [%s]: %s", tostring(st.run_id), tostring(st.waiting_kind), tostring(st.waiting_reason or "未通过交付把关"))
    if st.waiting_kind == "partial_delivery" or st.waiting_kind == "nothing_delivered" then
      items[#items + 1] = {
        id = "retry",
        title = "重跑被跳过的任务并继续执行",
        icon = "terminal",
      }
    elseif delivery.is_branch_error_acceptance(st) then
      items[#items + 1] = {
        id = "retry",
        title = "修复 clone 检出分支/工作树后重试验收",
        icon = "terminal",
      }
    else
      items[#items + 1] = {
        id = "retry",
        title = "重试对应步骤（重跑验收 / 汇总）",
        icon = "terminal",
      }
    end
    if delivery.gate_allows_action(st, "accept") then
      items[#items + 1] = {
        id = "accept",
        title = "接受当前现状并继续交付（记录在 state 与汇总中）",
        icon = "star",
      }
    end
    items[#items + 1] = {
      id = "resolve_gate",
      title = "打开交付闸门处理菜单…",
      icon = "gear",
    }
    items[#items + 1] = { id = "jump", title = "跳转到该项目工作区查看现场", icon = "terminal" }
    items[#items + 1] = { id = "later", title = "稍后处理", icon = "clock" }
  else
    title = string.format("⚠ %s · 需你拍板 [%s]: %s", tostring(st.run_id), tostring(st.waiting_kind or "gate"), tostring(st.waiting_reason or "请选择处理动作"))
    local cur_cond = (st.overrides and st.overrides.discuss) or (cfg.roles and cfg.roles.discuss and cfg.roles.discuss.profile) or "claude_opus"
    items[#items + 1] = {
      id = "reopen_discuss",
      title = "拉起指挥对话窗 (" .. tostring(cur_cond) .. ") 由指挥向你汇报并代办",
      subtitle = "适合原 Discuss 窗口已关闭或未响应时一键恢复指挥",
      icon = "person",
    }
    items[#items + 1] = {
      id = "resolve_gate",
      title = "直接处理该暂停闸门（重试 / 切备用模型 / 解冻 / 转交互 / 跳过）…",
      icon = "gear",
    }
    items[#items + 1] = { id = "jump", title = "跳转到该项目工作区查看现场", icon = "terminal" }
    items[#items + 1] = { id = "later", title = "稍后处理", icon = "clock" }
  end

  local choice = rex.ui.pick{ title = title, items = items }
  if not choice or choice == "later" then return { ok = true, deferred = true } end
  if choice == "jump" then
    return run_wf({ cmd = "reopen", repo_root = REPO_ROOT, run_dir = rdir, focus = true }, false)
  elseif choice == "resume_conductor" then
    return run_wf({ cmd = "resolve", repo_root = REPO_ROOT, run_dir = rdir, action = "resume_conductor" }, false)
  elseif choice == "extend_budget" then
    return run_wf({ cmd = "resolve", repo_root = REPO_ROOT, run_dir = rdir, action = "extend_budget" }, false)
  elseif choice == "retry" then
    return run_wf({ cmd = "resolve", repo_root = REPO_ROOT, run_dir = rdir, action = "retry" }, false)
  elseif choice == "accept" then
    return run_wf({ cmd = "resolve", repo_root = REPO_ROOT, run_dir = rdir, action = "accept" }, false)
  elseif choice == "cleanup" then
    return prompt_cleanup_for_run(rdir, st)
  elseif choice == "reopen_discuss" then
    local cur_cond = (st.overrides and st.overrides.discuss) or (cfg.roles and cfg.roles.discuss and cfg.roles.discuss.profile) or "claude_opus"
    return run_wf({ cmd = "override", repo_root = REPO_ROOT, run_dir = rdir, role = "conductor", profile = cur_cond, reopen_discuss = true }, false)
  elseif choice == "resolve_gate" then
    return do_wf_resolve_gate(ctx, { run_dir = rdir })
  end
  return { ok = true }
end

local function do_wf_acceptance_prompt(_ctx, args)
  local rdir = args.run_dir
  if not rdir or util.trim(rdir) == "" then error("missing run_dir", 0) end
  local st = state.load(rdir)
  if not st then error("cannot load state: " .. rdir, 0) end
  local stats = dag.completion_stats(st)
  local prompt_title = stats.skipped > 0
    and string.format(
      "%s partial delivery (%d/%d done, %d skipped: %s) — accept, push & clean up?",
      tostring(st.run_id), stats.done, stats.total, stats.skipped, table.concat(stats.skipped_ids, ", ")
    )
    or string.format("%s finished — accept, push & clean up?", tostring(st.run_id))
  local choice = rex.ui.pick{
    title = prompt_title,
    items = {
      { id = "push_clean_all", title = "Push branch back & delete clone + cache", subtitle = "Creates local branch " .. tostring(st.branch) .. " in origin repo", icon = "link" },
      { id = "push_clean_clone", title = "Push branch back & delete clone only", subtitle = "Keeps ~/.aiworkflow audit logs", icon = "document" },
      { id = "push_keep", title = "Push branch back & keep files", icon = "branch" },
      { id = "later", title = "Review summary first (decide later)", icon = "clock" },
    },
  }
  if not choice or choice == "later" then return { ok = true, deferred = true } end
  local pushed = run_wf({
    cmd = "push-back",
    repo_root = REPO_ROOT,
    run_dir = rdir,
    skip_prompt = true,
  }, false)
  if choice == "push_clean_all" then
    return { push = pushed, cleanup = run_wf({ cmd = "cleanup", repo_root = REPO_ROOT, run_dir = rdir, mode = "all" }, false) }
  elseif choice == "push_clean_clone" then
    return { push = pushed, cleanup = run_wf({ cmd = "cleanup", repo_root = REPO_ROOT, run_dir = rdir, mode = "clone" }, false) }
  end
  return { push = pushed, cleanup = { ok = true, cleaned = false } }
end

rex.action{
  name = "wf_new",
  title = "Workflow: New Requirement…",
  description = "Create a new oh-my-aiworkflow v2 run in its own Rex session",
  category = "Workflow",
  keywords = "ai workflow requirement new intake",
  args = {
    repo = "string?",
    cwd = "string?",
    work = "string?",
    goal = "string?",
    as_is = "boolean?",
    discuss_profile = "string?",
  },
  run = do_wf_new,
}

rex.action{
  name = "wf_status",
  title = "Workflow: Show Runs Status…",
  category = "Workflow",
  keywords = "ai workflow status dashboard",
  run = do_wf_status,
}

rex.action{
  name = "wf_board",
  title = "Workflow: Open Progress Board…",
  description = "Open (or focus) the live auto-refreshing progress split-pane below Discuss",
  category = "Workflow",
  keywords = "ai workflow board progress dashboard split live",
  args = { run_dir = "string?" },
  run = do_wf_board,
}

rex.action{
  name = "wf_review_plan",
  title = "Workflow: Review Plan & Complexity…",
  description = "Run a fresh zero-memory independent critic over 01-spec.md & 02-plan.json before approving dispatch",
  category = "Workflow",
  keywords = "ai workflow plan review complexity critic fable",
  args = { run_dir = "string?" },
  run = do_wf_review_plan,
}

rex.action{
  name = "wf_approve_plan",
  title = "Workflow: Approve Plan & Dispatch…",
  category = "Workflow",
  keywords = "ai workflow approve plan dispatch",
  args = { run_dir = "string?" },
  run = do_wf_approve_plan,
}

rex.action{
  name = "wf_override",
  title = "Workflow: Override Model for Role…",
  description = "Switch which tool/model/effort handles any role for the selected run (for discuss, replaces the active Discuss tab)",
  category = "Workflow",
  keywords = "ai workflow model override quota switch",
  args = { run_dir = "string?", role = "string?", profile = "string?" },
  run = do_wf_override,
}

rex.action{
  name = "wf_resolve_gate",
  title = "Workflow: Resolve Waiting Gate…",
  description = "Respond to quota exhaustion, thrashing, max-rounds, conflict, or spec-change gate",
  category = "Workflow",
  keywords = "ai workflow gate quota blocked retry escalate",
  args = { run_dir = "string?" },
  run = do_wf_resolve_gate,
}

rex.action{
  name = "wf_cr",
  title = "Workflow: Submit Change Request (CR)…",
  description = "Freeze new dispatches and log a spec/plan change request",
  category = "Workflow",
  keywords = "ai workflow change request spec cr freeze",
  args = { run_dir = "string?" },
  run = do_wf_cr,
}

rex.action{
  name = "wf_resume_daemon",
  title = "Workflow: Resume Orchestrator Daemon…",
  category = "Workflow",
  keywords = "ai workflow daemon resume watch",
  args = { run_dir = "string?" },
  run = do_wf_resume_daemon,
}

rex.action{
  name = "wf_push_back",
  title = "Workflow: Accept & Push Branch Back to Origin…",
  description = "Push the completed demand branch back to the local origin repo without touching its checked-out branch",
  category = "Workflow",
  keywords = "ai workflow accept push merge finish",
  args = { run_dir = "string?" },
  run = do_wf_push_back,
}

rex.action{
  name = "wf_cleanup",
  title = "Workflow: Cleanup Completed Run…",
  description = "Delete clone, worktrees, and optionally cache logs for a done or aborted run",
  category = "Workflow",
  keywords = "ai workflow cleanup delete remove done",
  args = { run_dir = "string?" },
  run = do_wf_cleanup,
}

rex.action{
  name = "wf_discard",
  title = "Workflow: Abort & Discard Run…",
  description = "Immediately stop daemon, delete clone/worktrees/cache, and close the run's Rex workspace",
  category = "Workflow",
  keywords = "ai workflow abort discard cancel delete kill",
  args = { run_dir = "string?", close_session = "boolean?" },
  run = do_wf_discard,
}

rex.action{
  name = "wf_cleanup_prompt",
  title = "Workflow: Cleanup Prompt…",
  category = "Workflow",
  keywords = "ai workflow cleanup prompt",
  args = { run_dir = "string" },
  run = function(_ctx, args)
    local st = state.load(args.run_dir)
    if not st then error("cannot load state: " .. args.run_dir, 0) end
    return prompt_cleanup_for_run(args.run_dir, st)
  end,
}

rex.action{
  name = "wf_acceptance_prompt",
  title = "Workflow: Acceptance Prompt…",
  category = "Workflow",
  keywords = "ai workflow acceptance prompt",
  args = { run_dir = "string" },
  run = do_wf_acceptance_prompt,
}

rex.action{
  name = "wf_gate_alert",
  title = "Workflow: Proactive Gate Alert…",
  description = "Fallback cross-device alert when a run pauses and the interactive Discuss conductor is paused or closed",
  category = "Workflow",
  keywords = "ai workflow gate alert notify",
  args = { run_dir = "string" },
  run = do_wf_gate_alert,
}

rex.action{
  name = "wf_menu",
  title = "Workflow: Open Menu…",
  description = "Show all oh-my-aiworkflow v2 actions in the command palette",
  category = "Workflow",
  keywords = "ai workflow menu",
  args = { cwd = "string?" },
  run = function(ctx, args)
    local choice = rex.ui.pick{
      title = "oh-my-aiworkflow",
      placeholder = "Choose workflow action…",
      items = {
        { id = "new", title = "New Requirement…", subtitle = "Pick repo (non-git = discuss only), open session & TUI", icon = "plus" },
        { id = "board", title = "Open Progress Board…", subtitle = "Open live progress box split-pane below Discuss", icon = "terminal" },
        { id = "status", title = "Show Runs Status…", subtitle = "Pick a run & jump to its session", icon = "document" },
        { id = "review_plan", title = "Review Plan & Complexity…", subtitle = "Zero-memory independent review of spec, decomposition & task difficulty", icon = "star" },
        { id = "approve", title = "Approve Plan & Dispatch…", subtitle = "Confirm reviewed tasks & start daemon", icon = "branch" },
        { id = "override", title = "Override Model for Role…", subtitle = "Switch model for any role (for discuss, replaces Discuss window)", icon = "gear" },
        { id = "gate", title = "Resolve Waiting Gate…", subtitle = "Retry, escalate to TUI, fallback, skip, unfreeze", icon = "tag" },
        { id = "cr", title = "Submit Change Request (CR)…", subtitle = "Freeze new dispatches & log spec change", icon = "code" },
        { id = "resume", title = "Resume Orchestrator Daemon…", subtitle = "Restart background event loop", icon = "terminal" },
        { id = "push", title = "Accept & Push Branch Back…", subtitle = "Push demand branch to local origin & prompt cleanup", icon = "link" },
        { id = "cleanup", title = "Cleanup Completed Run…", subtitle = "Delete clone, worktrees, and/or cache logs", icon = "clock" },
        { id = "discard", title = "Abort & Discard Run…", subtitle = "Stop daemon, wipe ~/aiw + ~/.aiworkflow dirs & close workspace", icon = "tag" },
      },
    }
    if not choice then return end
    if choice == "new" then return do_wf_new(ctx, { cwd = args.cwd })
    elseif choice == "board" then return do_wf_board(ctx, {})
    elseif choice == "status" then return do_wf_status(ctx, {})
    elseif choice == "review_plan" then return do_wf_review_plan(ctx, {})
    elseif choice == "approve" then return do_wf_approve_plan(ctx, {})
    elseif choice == "override" then return do_wf_override(ctx, {})
    elseif choice == "gate" then return do_wf_resolve_gate(ctx, {})
    elseif choice == "cr" then return do_wf_cr(ctx, {})
    elseif choice == "resume" then return do_wf_resume_daemon(ctx, {})
    elseif choice == "push" then return do_wf_push_back(ctx, {})
    elseif choice == "cleanup" then return do_wf_cleanup(ctx, {})
    elseif choice == "discard" then return do_wf_discard(ctx, {})
    end
  end,
}

-- No global shortcut bound by default; launch via `wf` / `wf menu` / `rex do wf_menu`
-- or Command Palette (Cmd+Shift+P -> "Workflow").
