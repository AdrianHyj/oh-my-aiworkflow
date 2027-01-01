-- Conductor ("指挥") handover & live monitoring feed module.
-- Ensures switching the conductor transfers ALL context (captured conversation transcript,
-- spec/plan/CR documents, per-task artifacts, in-flight workers, waiting gates) to the new
-- conductor, cascades all conductor duties (discuss + plan + triage + summary), preempts
-- stale conductor calls, and keeps background wf_daemon monitoring alive.

local util = require("util")
local config = require("config")
local state = require("state")
local dag = require("dag")
local delivery = require("delivery")
local rexc = require("rex_compat")

local M = {}

M.CONDUCTOR_ROLES = { "discuss", "plan", "triage", "summary" }

function M.is_conductor_switch(role, single_role)
  if role == "conductor" then return true end
  if role == "discuss" and single_role ~= true then return true end
  return false
end

function M.is_conductor_subrole(role)
  return role == "discuss" or role == "plan" or role == "triage" or role == "summary"
end

function M.handoff_dir(rdir)
  return util.join_path(rdir, "handoff")
end

function M.handoff_doc_path(rdir)
  return util.join_path(M.handoff_dir(rdir), "conductor-handoff.md")
end

function M.live_feed_path(rdir)
  return util.join_path(M.handoff_dir(rdir), "live-feed.log")
end

function M.append_live_feed(rdir, kind, msg)
  local hdir = M.handoff_dir(rdir)
  util.mkdir_p(hdir)
  local fpath = M.live_feed_path(rdir)
  local line = string.format("[%s] [%s] %s\n", util.now_iso(), tostring(kind), tostring(msg))
  local existing = util.read_file(fpath) or ""
  -- Bound file size to ~64 KiB tail
  if #existing > 65536 then
    existing = "...(older entries trimmed)...\n" .. existing:sub(#existing - 49152 + 1)
  end
  util.atomic_write(fpath, existing .. line)
end

-- Clean terminal box-drawing / spinner noise lightly for the inline excerpt while keeping raw file intact
local function clean_transcript_excerpt(raw, max_chars)
  if type(raw) ~= "string" or util.trim(raw) == "" then return "(无历史终端输出)" end
  local kept = {}
  for _, line in ipairs(util.split_lines(raw)) do
    local t = util.trim(line)
    -- Skip pure horizontal rule lines
    if t ~= "" and not t:match("^[─━═%-_]+$") then
      kept[#kept + 1] = line
    end
  end
  local joined = table.concat(kept, "\n")
  return util.tail_text(joined, max_chars or 10000)
end

local function list_existing_task_files(rdir, tid)
  local tdir = state.task_dir(rdir, tid)
  local names = util.list_dir(tdir)
  local files = {}
  for _, name in ipairs(names) do
    if name ~= "logs" then
      files[#files + 1] = util.join_path(tdir, name)
    end
  end
  table.sort(files)
  return files
end

function M.capture_and_build_bundle(cfg, rdir, st, old_profile, new_profile, old_blocks)
  local hdir = M.handoff_dir(rdir)
  util.mkdir_p(hdir)
  local ts = os.time()

  -- 1. Capture full scrollback from old Discuss block(s) BEFORE closing them
  local transcript_paths = {}
  local combined_transcripts = {}
  for idx, bid in ipairs(old_blocks or {}) do
    local text = nil
    pcall(function()
      text = rexc.capture(bid, { max_bytes = 262144, trim = true }, st.session_id)
    end)
    if type(text) == "string" and util.trim(text) ~= "" then
      local tpath = util.join_path(hdir, string.format("discuss-transcript-%d-%d.txt", ts, idx))
      util.atomic_write(tpath, text)
      transcript_paths[#transcript_paths + 1] = tpath
      combined_transcripts[#combined_transcripts + 1] = text
    end
  end

  -- 2. Summarize active in-flight runs & task matrix
  local active_lines = {}
  local active_count = 0
  for _, rec in pairs(st.active_runs or {}) do
    active_count = active_count + 1
    active_lines[#active_lines + 1] = string.format(
      "- `%s` · phase=`%s` · role=`%s` · model=`%s/%s` · round=%s · log=`%s`%s",
      tostring(rec.task_id or "RUN"),
      tostring(rec.phase),
      tostring(rec.role),
      tostring(rec.tool),
      tostring(rec.model),
      tostring(rec.round or 1),
      tostring(rec.log_path or "-"),
      rec.preempted_by_conductor_switch and " **(已抢占并将由新指挥重跑)**" or " **(正在后台运行，完成后由你接手结果与裁决)**"
    )
  end

  local task_lines = {}
  for _, tid in ipairs(st.task_order or {}) do
    local t = st.tasks[tid]
    if t then
      local files = list_existing_task_files(rdir, tid)
      local wait_note = t.waiting_human and string.format(" · **WAITING(%s): %s**", tostring(t.waiting_kind), tostring(t.waiting_reason)) or ""
      task_lines[#task_lines + 1] = string.format(
        "- **%s** (`%s`, round=%d, complexity=%s, model=%s): %s%s",
        tid,
        tostring(t.status),
        tonumber(t.round) or 0,
        tostring(t.complexity or "-"),
        tostring(t.last_profile or t.coder_profile or "-"),
        tostring(t.title or ""),
        wait_note
      )
      if #files > 0 then
        task_lines[#task_lines + 1] = "  - 产物文件: `" .. table.concat(files, "`, `") .. "`"
      end
    end
  end

  local cr_lines = {}
  for _, cr in ipairs(st.changes or {}) do
    cr_lines[#cr_lines + 1] = string.format("- **%s**: %s (`%s`)", tostring(cr.id), tostring(cr.reason), tostring(cr.path))
  end

  local event_lines = {}
  local evs = st.events or {}
  for i = math.max(1, #evs - 14), #evs do
    local e = evs[i]
    if e then
      event_lines[#event_lines + 1] = string.format("- `%s` [%s] %s", tostring(e.at), tostring(e.kind), tostring(e.msg))
    end
  end

  -- 3. Check daemon status
  local lp = state.lock_path(rdir)
  local daemon_alive = false
  local daemon_pid = nil
  if util.file_exists(lp) then
    local lk = util.read_json(lp)
    if lk and lk.pid and util.is_pid_alive(lk.pid) then
      daemon_alive = true
      daemon_pid = lk.pid
    end
  end

  -- 4. Write comprehensive conductor-handoff.md
  local doc = {
    "# 指挥交接包（Conductor Handover Bundle）",
    "",
    string.format("- **交接时间**: `%s`", util.now_iso()),
    string.format("- **指挥切换**: `%s` → **`%s`**（已统一接管 `discuss` / `plan` / `triage` / `summary` 全部指挥职责）", tostring(old_profile or "default"), tostring(new_profile)),
    string.format("- **Run ID**: `%s` · **当前阶段**: `%s` · **分支**: `%s`", tostring(st.run_id), tostring(st.stage), tostring(st.branch or "(纯讨论)")),
    string.format("- **原项目目录**: `%s`", tostring(st.origin_repo or "-")),
    string.format("- **工作克隆目录**: `%s` (cloned=%s)", tostring(st.clone_dir or "(尚未 clone，待 approve-plan)"), tostring(st.cloned == true)),
    string.format("- **后台监控编排器 (`wf_daemon`)**: `%s` · 日志: `%s`", daemon_alive and ("运行中 pid=" .. tostring(daemon_pid)) or "未启动/待启动", util.join_path(rdir, "daemon.log")),
    string.format("- **实时任务反馈流**: `%s`", M.live_feed_path(rdir)),
    "",
    "## 1. 核心文档与状态文件",
    string.format("- **State 真相源**: `%s`", state.state_path(rdir)),
    string.format("- **Spec 文档 (v%d)**: `%s`", tonumber(st.spec_version) or 1, tostring(st.spec_path or "-")),
    string.format("- **Plan 文档**: `%s`", tostring(st.plan_path or "(尚未生成)")),
  }

  if #cr_lines > 0 then
    doc[#doc + 1] = "- **变更单 (CR)**:"
    for _, l in ipairs(cr_lines) do doc[#doc + 1] = "  " .. l end
  end

  if st.waiting_human then
    doc[#doc + 1] = ""
    doc[#doc + 1] = string.format("## 2. 当前等待人工/指挥处理的闸门 (`%s`)", tostring(st.waiting_kind))
    doc[#doc + 1] = "- 原因: " .. tostring(st.waiting_reason)
    doc[#doc + 1] = "- 可用动作: `wf resolve run_dir=" .. rdir .. " action=retry|escalate|fallback|skip|unfreeze|extend_budget|abort`"
  end

  doc[#doc + 1] = ""
  doc[#doc + 1] = string.format("## 3. 正在后台运行的模型调用（共 %d 个）", active_count)
  if #active_lines > 0 then
    for _, l in ipairs(active_lines) do doc[#doc + 1] = l end
  else
    doc[#doc + 1] = "- （当前无正在运行的后台子进程）"
  end

  doc[#doc + 1] = ""
  doc[#doc + 1] = string.format("## 4. 任务进度与产物清单（共 %d 个任务）", #(st.task_order or {}))
  if #task_lines > 0 then
    for _, l in ipairs(task_lines) do doc[#doc + 1] = l end
  else
    doc[#doc + 1] = "- （尚未进入任务分拆阶段）"
  end

  doc[#doc + 1] = ""
  doc[#doc + 1] = "## 5. 最近编排事件记录"
  if #event_lines > 0 then
    for _, l in ipairs(event_lines) do doc[#doc + 1] = l end
  else
    doc[#doc + 1] = "- （暂无）"
  end

  doc[#doc + 1] = ""
  doc[#doc + 1] = "## 6. 上一任指挥终端完整对话记录"
  if #transcript_paths > 0 then
    for _, tp in ipairs(transcript_paths) do
      doc[#doc + 1] = "- 完整原始记录文件: `" .. tp .. "`"
    end
    doc[#doc + 1] = ""
    doc[#doc + 1] = "### 最近对话摘录（供立即无缝续接，勿让用户重复已聊内容）"
    doc[#doc + 1] = "```text"
    doc[#doc + 1] = clean_transcript_excerpt(table.concat(combined_transcripts, "\n\n---\n\n"), 10000)
    doc[#doc + 1] = "```"
  else
    doc[#doc + 1] = "- （未捕获到上一任终端滚动记录，请以 `01-spec.md` 与 `state.json` 为准）"
  end

  local hpath = M.handoff_doc_path(rdir)
  util.atomic_write(hpath, table.concat(doc, "\n") .. "\n")
  M.append_live_feed(rdir, "handover", string.format("conductor switched %s -> %s (active_runs=%d, stage=%s)", tostring(old_profile or "default"), tostring(new_profile), active_count, tostring(st.stage)))

  return {
    handoff_path = hpath,
    transcript_paths = transcript_paths,
    live_feed_path = M.live_feed_path(rdir),
    has_active_work = (active_count > 0) or (st.stage == "dispatch" or st.stage == "working" or st.stage == "verify" or st.stage == "summary"),
    daemon_alive = daemon_alive,
  }
end

-- Resolve a filesystem path to its canonical real path (resolves symlinks such as
-- /tmp -> /private/tmp on macOS, even when trailing leaf directories do not exist yet).
-- Never lexically folds `..` before physical symlink resolution, preserves valid
-- whitespace in path components (e.g. trailing spaces), and returns nil on error
-- (including nonexistent trailing segments containing `..`, control chars, or symlink loops).
function M.resolve_real_path(path)
  if type(path) ~= "string" or util.trim(path) == "" then
    return nil, "empty path"
  end
  if path:find("[%z\r\n]") then
    return nil, "invalid path characters"
  end
  local expanded = util.expand_home(path)
  if type(expanded) ~= "string" or util.trim(expanded) == "" then
    return nil, "empty path after home expansion"
  end
  local sh_script = table.concat({
    'p="$1"',
    "nl='\n'",
    'case "$p" in /*) ;; *) p="$PWD/$p" ;; esac',
    'tail=""',
    'hops=0',
    'while [ -n "$p" ]; do',
    '  while [ "$p" != "/" ] && [ "${p%/}" != "$p" ]; do p="${p%/}"; done',
    '  if [ -d "$p" ]; then',
    '    base=$(CDPATH= cd -P -- "$p" 2>/dev/null && pwd -P && printf x) || exit 1',
    '    base="${base%x}"',
    '    base="${base%$nl}"',
    '    if [ -n "$tail" ]; then',
    '      if [ "$base" = "/" ]; then printf "/%s\\n" "$tail"; else printf "%s/%s\\n" "$base" "$tail"; fi',
    '    else',
    '      printf "%s\\n" "$base"',
    '    fi',
    '    exit 0',
    '  fi',
    '  if [ -L "$p" ]; then',
    '    if [ "$hops" -ge 20 ]; then exit 1; fi',
    '    hops=$((hops + 1))',
    '    target=$(readlink "$p" && printf x) || exit 1',
    '    target="${target%x}"',
    '    target="${target%$nl}"',
    '    [ -n "$target" ] || exit 1',
    '    case "$target" in',
    '      /*) p="$target" ;;',
    '      *)',
    '        parent=$(dirname -- "$p" && printf x) || exit 1',
    '        parent="${parent%x}"',
    '        parent="${parent%$nl}"',
    '        if [ "$parent" = "/" ]; then p="/$target"; else p="$parent/$target"; fi',
    '        ;;',
    '    esac',
    '    continue',
    '  fi',
    '  if [ -n "$tail" ] && [ -e "$p" ]; then',
    '    exit 1',
    '  fi',
    '  if [ "$p" = "/" ]; then exit 1; fi',
    '  seg=$(basename -- "$p" && printf x) || exit 1',
    '  seg="${seg%x}"',
    '  seg="${seg%$nl}"',
    '  if [ "$seg" = ".." ]; then exit 1; fi',
    '  if [ "$seg" != "." ] && [ "$seg" != "/" ] && [ -n "$seg" ]; then',
    '    if [ -n "$tail" ]; then tail="$seg/$tail"; else tail="$seg"; fi',
    '  fi',
    '  parent=$(dirname -- "$p" && printf x) || exit 1',
    '  parent="${parent%x}"',
    '  parent="${parent%$nl}"',
    '  if [ "$parent" = "$p" ]; then exit 1; fi',
    '  p="$parent"',
    'done',
    'exit 1',
  }, "\n")
  local r, err = rex.exec({ "sh", "-c", sh_script, "wf-realpath", expanded })
  if not r or not r.ok then
    return nil, "failed to resolve real path: " .. tostring(path) .. (err and (" (" .. tostring(err) .. ")") or "")
  end
  local out = tostring(r.stdout or "")
  if out:sub(-1) == "\n" then
    out = out:sub(1, -2)
  end
  if out == "" or out:sub(1, 1) ~= "/" or out:find("[%z\r\n]") then
    return nil, "invalid resolved real path for: " .. tostring(path)
  end
  if out ~= "/" then out = out:gsub("/+$", "") end
  if out == "/.." or util.ends_with(out, "/..") or out:find("/../", 1, true) ~= nil then
    return nil, "unresolved parent traversal in path: " .. tostring(path)
  end
  return out
end

-- Verify that run_dir lives strictly inside cfg.settings.cache_root (after resolving real paths).
function M.check_run_dir_in_cache_root(cfg, rdir)
  if type(rdir) ~= "string" or util.trim(rdir) == "" then
    return false, "refused: empty run_dir"
  end
  if type(cfg) ~= "table" then
    return false, "refused: missing config to verify cache_root"
  end
  local cache_root = (cfg.settings and cfg.settings.cache_root) or "~/.aiworkflow"
  local real_cache, cerr = M.resolve_real_path(cache_root)
  if not real_cache or real_cache == "" or real_cache == "/" then
    return false, "refused: invalid cache_root (" .. tostring(cache_root) .. "): " .. tostring(cerr or "unresolved")
  end
  local real_rdir, rerr = M.resolve_real_path(rdir)
  if not real_rdir or real_rdir == "" then
    return false, "refused: invalid run_dir (" .. tostring(rdir) .. "): " .. tostring(rerr or "unresolved")
  end
  if real_rdir == real_cache or not util.starts_with(real_rdir, real_cache .. "/") then
    return false, string.format(
      "refused: run_dir (%s -> %s) is outside configured cache_root (%s -> %s)",
      tostring(rdir), tostring(real_rdir), tostring(cache_root), tostring(real_cache)
    )
  end
  return true, real_rdir, real_cache
end

-- Ensure wf_daemon is running if the workflow is in an active execution stage
function M.ensure_daemon_alive(repo_root, rdir, st, cfg)
  local eff_cfg = cfg
  if type(eff_cfg) ~= "table" then
    if type(repo_root) ~= "string" or util.trim(repo_root) == "" then
      local reason = "refused to start daemon: missing repo_root/cfg to verify cache_root"
      return { needed = true, started = false, refused = true, ok = false, error = reason }, reason
    end
    local loaded, cerr = config.load_models(repo_root)
    if not loaded then
      local reason = "refused to start daemon: failed to load models config from " .. tostring(repo_root) .. ": " .. tostring(cerr)
      return { needed = true, started = false, refused = true, ok = false, error = reason }, reason
    end
    eff_cfg = loaded
  end
  local ok_dir, real_or_err = M.check_run_dir_in_cache_root(eff_cfg, rdir)
  if not ok_dir then
    return { needed = true, started = false, refused = true, ok = false, error = real_or_err }, real_or_err
  end
  local canon_rdir = real_or_err

  if not st or st.is_git == false or not st.cloned or not st.clone_dir then
    return { needed = false }
  end
  if st.stage ~= "dispatch" and st.stage ~= "working" and st.stage ~= "verify" then
    local has_active = false
    for _ in pairs(st.active_runs or {}) do has_active = true; break end
    if not has_active then return { needed = false } end
  end

  local lp = state.lock_path(canon_rdir)
  if util.file_exists(lp) then
    local lk = util.read_json(lp)
    if lk and lk.pid and util.is_pid_alive(lk.pid) then
      return { needed = true, already_running = true, pid = lk.pid }
    end
  end

  local rex_bin = (os.getenv("HOME") or "") .. "/.local/bin/rex"
  if not util.file_exists(rex_bin) then rex_bin = "rex" end
  local main_lua = util.join_path(repo_root, "lua", "main.lua")
  local dlog = util.join_path(canon_rdir, "daemon.log")
  local json_args = rex.json.encode({ cmd = "daemon", repo_root = repo_root, run_dir = canon_rdir })
  local argv
  if st.session_id and st.session_id ~= "" then
    argv = { "sh", "-c", 'exec "$1" do -s "$2" "$3" --args "$4" >> "$5" 2>&1', "wf-daemon", rex_bin, st.session_id, main_lua, json_args, dlog }
  else
    argv = { "sh", "-c", 'exec "$1" do "$2" --args "$3" >> "$4" 2>&1', "wf-daemon", rex_bin, main_lua, json_args, dlog }
  end
  local h, err = rex.exec.start(argv, { detach = true })
  if not h then return { needed = true, started = false, error = tostring(err) } end
  return { needed = true, started = true, pid = h.pid }
end

-- Check pending conductor handover ACK:
--   - "confirmed" : ack_path exists & new block alive -> close old_blocks NOW, clear pending_handover!
--   - "rolled_back": new block vanished or exited before writing ack_path -> keep old_blocks open,
--                    restore old labels & roll overrides back to old_profile!
--   - "timeout"    : timed out without ACK -> keep old_blocks open safely, log warning, clear pending watcher
--   - "pending"    : still waiting for new conductor to finish reading handover and write ack_path
function M.reconcile_pending_handover(rdir, st)
  local ph = st and st.pending_handover
  if type(ph) ~= "table" then return { status = "none" } end

  local sid = st.session_id
  local ack_ok = ph.ack_path and util.file_exists(ph.ack_path)
  local new_alive = ph.new_block_id and rexc.block_exists(ph.new_block_id, sid)
  local new_failed = false
  if ph.meta_path and util.file_exists(ph.meta_path) then
    local meta = util.read_json(ph.meta_path)
    if meta and (meta.status == "error" or meta.status == "done" or meta.status == "interrupted" or meta.status == "timeout") then
      new_failed = true
    end
  end
  if not new_alive and (os.time() - (tonumber(ph.started_epoch) or 0)) >= 2 then
    new_failed = true
  end

  if ack_ok and not new_failed then
    local closed = {}
    for _, obid in ipairs(ph.old_blocks or {}) do
      if obid ~= ph.new_block_id then
        local ok_c = pcall(rexc.close_block, sid, obid)
        if ok_c then closed[#closed + 1] = obid end
      end
    end
    st.pending_handover = nil
    state.record_event(st, "handover_confirmed", string.format("new conductor (%s) confirmed handover; closed %d old Discuss pane(s)", tostring(ph.new_profile), #closed), { closed = closed })
    M.append_live_feed(rdir, "handover_confirmed", string.format("new conductor %s wrote ACK; closed old pane(s)", tostring(ph.new_profile)))
    state.save(rdir, st, { is_control = true })
    return { status = "confirmed", closed = closed }
  end

  if new_failed and not ack_ok then
    -- Rollback: keep old Discuss window(s) open, restore their titles & overrides!
    local prev_prof = ph.old_profile
    for _, crole in ipairs(M.CONDUCTOR_ROLES) do
      if prev_prof and prev_prof ~= "default" then
        st.overrides[crole] = prev_prof
      else
        st.overrides[crole] = nil
      end
    end
    local restored_bid = ph.old_blocks and ph.old_blocks[1] or nil
    if restored_bid and sid then
      pcall(function()
        rexc.ensure_attached(sid)
        rex.session.set_block_label{ session_id = sid, block_id = restored_bid, label = tostring(st.work) .. " : discuss" }
        if ph.old_window_id then
          rex.session.set_window_label{ session_id = sid, window_id = ph.old_window_id, label = tostring(st.work) .. " : Discuss" }
        end
      end)
      st.discuss_block_id = restored_bid
      st.discuss_window_id = ph.old_window_id
    end
    -- Close dead replacement block if still lingering with --keep-open
    if ph.new_block_id and new_alive then
      pcall(rexc.close_block, sid, ph.new_block_id)
    end
    local msg = string.format("new conductor '%s' exited before confirming handover; kept old conductor '%s' open and rolled back overrides", tostring(ph.new_profile), tostring(prev_prof or "default"))
    st.warnings[#st.warnings + 1] = msg
    st.pending_handover = nil
    state.record_event(st, "handover_rolled_back", msg)
    M.append_live_feed(rdir, "handover_rolled_back", msg)
    state.save(rdir, st, { is_control = true })
    return { status = "rolled_back", reason = msg }
  end

  local elapsed = os.time() - (tonumber(ph.started_epoch) or os.time())
  local limit = tonumber(ph.timeout_seconds) or 180
  if elapsed >= limit then
    local msg = string.format("new conductor '%s' has not written handover ACK after %ds; keeping old Discuss window open for safety", tostring(ph.new_profile), elapsed)
    st.warnings[#st.warnings + 1] = msg
    state.record_event(st, "handover_ack_timeout", msg)
    M.append_live_feed(rdir, "handover_ack_timeout", msg)
    -- Mark timeout_logged so daemon can still close old_blocks later if ACK eventually lands, without spamming warnings
    ph.timeout_logged = true
    state.save(rdir, st, { is_control = true })
    return { status = "timeout", reason = msg }
  end

  return { status = "pending" }
end

function M.spawn_handover_watcher(repo_root, rdir)
  local rex_bin = (os.getenv("HOME") or "") .. "/.local/bin/rex"
  if not util.file_exists(rex_bin) then rex_bin = "rex" end
  local main_lua = util.join_path(repo_root, "lua", "main.lua")
  local wlog = util.join_path(M.handoff_dir(rdir), "watcher.log")
  local json_args = rex.json.encode({ cmd = "wait-handover", repo_root = repo_root, run_dir = rdir })
  local argv = { "sh", "-c", 'exec "$1" do "$2" --args "$3" >> "$4" 2>&1', "wf-handover-watch", rex_bin, main_lua, json_args, wlog }
  return rex.exec.start(argv, { detach = true })
end

-- Generate a consolidated summary of all subtasks that finished or parked while the conductor was paused on quota
function M.write_recovery_report(rdir, st)
  local hdir = M.handoff_dir(rdir)
  util.mkdir_p(hdir)
  local rpath = util.join_path(hdir, "recovery-report.md")
  local lines = {
    "# 指挥额度恢复 · 停机期间子任务完成汇报",
    "",
    string.format("- **恢复时间**: `%s`", util.now_iso()),
    string.format("- **恢复指挥**: `%s`", tostring(st.conductor_profile_locked or (st.overrides and st.overrides.discuss) or "default")),
    string.format("- **Run ID**: `%s` · **当前阶段**: `%s`", tostring(st.run_id), tostring(st.stage)),
    "",
    "## 停机期间已跑完或待指挥处理的子任务",
  }
  local reps = st.pending_conductor_reports or {}
  if #reps == 0 then
    lines[#lines + 1] = "- （停机期间无新增完成的子任务）"
  else
    for _, rep in ipairs(reps) do
      lines[#lines + 1] = string.format(
        "- **%s** (round=%s): outcome=`%s` · findings=%s · review=`%s` · test=`%s` · diff=`%s`",
        tostring(rep.task_id),
        tostring(rep.round or 1),
        tostring(rep.outcome),
        tostring(rep.findings or 0),
        tostring(rep.review_path or "-"),
        tostring(rep.test_log or "-"),
        tostring(rep.diff_path or "-")
      )
    end
  end
  util.atomic_write(rpath, table.concat(lines, "\n") .. "\n")
  M.append_live_feed(rdir, "conductor_resumed", "conductor quota recovered; generated " .. rpath)
  return rpath
end

local function one_line_clean(s, max_len)
  s = tostring(s or ""):gsub("[\r\n\t]+", " ")
  s = util.trim(s)
  if max_len and #s > max_len then
    -- Safe UTF-8 boundary clip
    local cut = max_len
    while cut > 0 and s:byte(cut + 1) and s:byte(cut + 1) >= 0x80 and s:byte(cut + 1) < 0xC0 do
      cut = cut - 1
    end
    s = s:sub(1, cut) .. "..."
  end
  return s
end

local function inspect_discuss_osc_state(session_id, block_id)
  local is_working = false
  local parts = {}
  local ok_ps, recs = pcall(rexc.program_status, block_id, session_id)
  if ok_ps and type(recs) == "table" then
    for _, r in ipairs(recs) do
      if type(r) == "table" then
        if r.state == "working" then is_working = true end
        parts[#parts + 1] = tostring(r.id or "") .. ":" .. tostring(r.state or "") .. ":" .. tostring(r.updated_at or "")
      end
    end
  end
  table.sort(parts)
  return is_working, table.concat(parts, "|")
end

function M.is_discuss_alive(st)
  if type(st) ~= "table" then return false end
  local alive = st.session_id and st.discuss_block_id and st.discuss_block_id ~= ""
    and rexc.block_exists(st.discuss_block_id, st.session_id)
  if alive then
    local ok_pr, proc = pcall(rexc.process, st.discuss_block_id, st.session_id)
    if not ok_pr or type(proc) ~= "table" or not proc.child then
      alive = false
    end
  end
  return alive == true
end

-- Fallback direct Rex UI popup when the Conductor CANNOT speak for itself
-- (e.g. Conductor itself hit quota `conductor_paused`, Discuss pane was closed, or 3 send attempts got no reaction).
function M.trigger_direct_user_alert(cfg, rdir, st, alert_key)
  if not st or not alert_key then return false end
  if not (cfg and cfg.settings and cfg.settings.auto_prompt_on_complete ~= false) then
    return false
  end
  if st.last_fallback_alert_key == alert_key then
    return false
  end
  local rex_bin = (os.getenv("HOME") or "") .. "/.local/bin/rex"
  if not util.file_exists(rex_bin) then rex_bin = "rex" end
  local action_name = (st.waiting_kind == "acceptance") and "wf_acceptance_prompt" or "wf_gate_alert"
  local ok_start, h = pcall(function()
    return rex.exec.start({ rex_bin, "do", action_name, "run_dir=" .. rdir }, { detach = true })
  end)
  if not ok_start or not h then return false end
  st.last_fallback_alert_key = alert_key
  state.record_event(st, "direct_alert", "popped direct Rex " .. action_name .. " to user: " .. tostring(st.waiting_kind or st.stage))
  M.append_live_feed(rdir, "direct_alert", "popped direct Rex " .. action_name .. " (" .. tostring(alert_key) .. ")")
  state.save(rdir, st)
  return true
end

local function capture_tail_sig(session_id, block_id)
  local txt = ""
  pcall(function()
    txt = rexc.capture(block_id, { max_bytes = 6144, trim = true }, session_id) or ""
  end)
  return txt, tostring(#txt) .. ":" .. util.tail_text(txt, 160)
end

local function has_conductor_replied_after_report(tail_txt)
  local _, end_pos = tail_txt:find("%[编排器自动汇报[^\r\n]*")
  if not end_pos then return false end
  local after = util.trim(tail_txt:sub(end_pos + 1))
  -- Filter out empty prompt lines (`>` or border rules)
  after = after:gsub("[─━═>%s]+", "")
  return #after >= 8
end

local function deliver_verified_to_discuss(cfg, rdir, st, notify_key, msg, event_label)
  if st.pending_handover then return false end
  local enabled = cfg and cfg.settings and (
    cfg.settings.force_notify_conductor == true
    or (cfg.settings.notify_conductor_on_gate ~= false and cfg.settings.auto_prompt_on_complete ~= false)
  )
  if not enabled then
    return false
  end

  -- If Conductor itself is paused on quota, it CANNOT speak in Discuss -> immediately pop direct alert to user!
  if st.conductor_paused then
    return M.trigger_direct_user_alert(cfg, rdir, st, "paused:" .. notify_key)
  end

  -- Check if Discuss block & interactive child process are alive
  local discuss_alive = M.is_discuss_alive(st)

  if not discuss_alive then
    -- Discuss TUI was closed/exited -> never stay silent! Pop direct Rex alert so user can reopen or resolve!
    return M.trigger_direct_user_alert(cfg, rdir, st, "nodiscuss:" .. notify_key)
  end

  local is_working, osc_sig = inspect_discuss_osc_state(st.session_id, st.discuss_block_id)
  local retry_wait = (cfg and cfg.settings and tonumber(cfg.settings.conductor_notify_retry_seconds)) or 6
  local ns = st.conductor_notify_state
  if type(ns) == "table" and ns.key == notify_key then
    if ns.confirmed then
      return false
    end
    local tail_txt, tail_sig = capture_tail_sig(st.session_id, st.discuss_block_id)
    local osc_woke = is_working or (osc_sig ~= "" and ns.baseline_osc_sig ~= nil and osc_sig ~= ns.baseline_osc_sig)
    local text_woke = (osc_sig == "") and (tail_sig ~= ns.baseline_tail_sig) and has_conductor_replied_after_report(tail_txt)
    if osc_woke or text_woke then
      ns.confirmed = true
      st.last_conductor_notify_key = notify_key
      state.save(rdir, st)
      return true
    end
    local elapsed = os.time() - (tonumber(ns.sent_epoch) or 0)
    if elapsed < retry_wait then
      return false
    end
    -- Conductor is STILL idle with no reaction -> retry Enter / resend, or escalate after 3 tries!
    local attempts = tonumber(ns.attempts) or 1
    if attempts >= 3 then
      ns.confirmed = true
      st.last_conductor_notify_key = notify_key
      state.save(rdir, st)
      return M.trigger_direct_user_alert(cfg, rdir, st, "unresponsive:" .. notify_key)
    end

    local rex_bin = (os.getenv("HOME") or "") .. "/.local/bin/rex"
    if not util.file_exists(rex_bin) then rex_bin = "rex" end
    local argv
    if tail_txt:find("%[编排器自动汇报", 1) ~= nil then
      -- Prompt text is already sitting un-submitted in the TUI input buffer -> send Enter key again!
      argv = { rex_bin, "send-key", "-s", st.session_id, "-b", st.discuss_block_id, "enter" }
    else
      argv = {
        "sh", "-c",
        '"$1" send -s "$2" -b "$3" "$4" && sleep 0.35 && exec "$1" send-key -s "$2" -b "$3" enter',
        "wf-notify-retry",
        rex_bin,
        st.session_id,
        st.discuss_block_id,
        msg,
      }
    end
    rex.exec.start(argv, { detach = true })
    ns.attempts = attempts + 1
    ns.sent_epoch = os.time()
    M.append_live_feed(rdir, "conductor_notify_retry", string.format("retry #%d waking Discuss conductor (%s)", ns.attempts, notify_key))
    state.save(rdir, st)
    return true
  end

  if st.last_conductor_notify_key == notify_key then
    return false
  end

  -- Wait if Conductor is currently mid-turn (`working`) before sending attempt #1
  if is_working then
    return false
  end

  local _, base_tail_sig = capture_tail_sig(st.session_id, st.discuss_block_id)
  local rex_bin = (os.getenv("HOME") or "") .. "/.local/bin/rex"
  if not util.file_exists(rex_bin) then rex_bin = "rex" end
  local argv = {
    "sh", "-c",
    '"$1" send -s "$2" -b "$3" "$4" && sleep 0.35 && exec "$1" send-key -s "$2" -b "$3" enter',
    "wf-notify-conductor",
    rex_bin,
    st.session_id,
    st.discuss_block_id,
    msg,
  }
  local h = rex.exec.start(argv, { detach = true })
  if not h then return false end

  st.conductor_notify_state = {
    key = notify_key,
    sent_epoch = os.time(),
    attempts = 1,
    confirmed = false,
    baseline_osc_sig = osc_sig,
    baseline_tail_sig = base_tail_sig,
  }
  state.record_event(st, "conductor_notified", event_label or ("notified Discuss conductor: " .. tostring(notify_key)))
  M.append_live_feed(rdir, "conductor_notified", string.format("pushed report to Discuss pane (%s)", tostring(notify_key)))
  state.save(rdir, st)
  return true
end

-- Push any un-notified human gate (`spec_change`, `quota`, `thrashing`, `conflict`, `acceptance`, `conductor_quota`, etc.)
-- into the live interactive Conductor pane (`<work> : Discuss`) with verified wakeup + retry,
-- or fall back to a direct cross-device Rex alert if the Conductor itself is paused/closed!
function M.notify_conductor_if_needed(cfg, rdir, st)
  if not st or not st.waiting_human then return false end

  local waiting_tid = nil
  local waiting_task = nil
  for _, tid in ipairs(st.task_order or {}) do
    local t = st.tasks and st.tasks[tid]
    if t and t.waiting_human then
      waiting_tid = tid
      waiting_task = t
      break
    end
  end

  local notify_key
  if st.waiting_kind == "acceptance" then
    notify_key = "acceptance:" .. tostring(st.summary_path or "done")
  else
    notify_key = string.format(
      "gate:%s:%s:%s:%s",
      tostring(st.waiting_kind or "gate"),
      tostring(waiting_tid or "RUN"),
      tostring((waiting_task and waiting_task.round) or 0),
      one_line_clean(st.waiting_reason or "", 80)
    )
  end

  local hdir = M.handoff_dir(rdir)
  util.mkdir_p(hdir)
  local brief_path = util.join_path(hdir, "latest-gate.md")

  local msg
  if st.waiting_kind == "acceptance" then
    local stats = dag.completion_stats(st)
    local is_partial = (stats.skipped > 0)
    local brief_lines = {
      is_partial
        and string.format("# 编排器自动汇报 · 待验收（部分交付：完成 %d/%d，跳过 %d）", stats.done, stats.total, stats.skipped)
        or "# 编排器自动汇报 · 待验收",
      "",
      "- 分支: `" .. tostring(st.branch or "-") .. "`",
    }
    if is_partial then
      brief_lines[#brief_lines + 1] = string.format(
        "- 交付范围: 部分交付（已完成 %d/%d 个任务，跳过 %d 个任务: %s）",
        stats.done, stats.total, stats.skipped, table.concat(stats.skipped_ids, ", ")
      )
    end
    brief_lines[#brief_lines + 1] = "- 汇总报告: `" .. tostring(st.summary_path or "(无，已由用户确认接受)") .. "`"
    brief_lines[#brief_lines + 1] = "- 状态文件: `" .. state.state_path(rdir) .. "`"
    brief_lines[#brief_lines + 1] = "- 用户确认推回命令: `wf push-back run_dir=" .. rdir .. " skip_prompt=true`"
    brief_lines[#brief_lines + 1] = "- 用户确认清理命令: `wf cleanup run_dir=" .. rdir .. " mode=clone`（或 `mode=all`）"
    brief_lines[#brief_lines + 1] = ""
    brief_lines[#brief_lines + 1] = is_partial
      and "请阅读汇总报告后向用户简明汇报部分交付范围（已完成与跳过任务）及各子任务结果（含被驳回的审查意见），并询问用户是否确认推回原仓库及清理工作目录。"
      or "请阅读汇总报告后向用户简明汇报各子任务结果（含被驳回的审查意见），并询问用户是否确认推回原仓库及清理工作目录。"
    util.atomic_write(brief_path, table.concat(brief_lines, "\n") .. "\n")
    msg = is_partial
      and string.format(
        "[编排器自动汇报 · 待验收（部分交付）] 已完成 %d/%d 个任务，跳过 %d 个任务 (%s)，请立即阅读 %s 向用户汇报验收总结并询问推回与清理方式。",
        stats.done, stats.total, stats.skipped, table.concat(stats.skipped_ids, ", "), brief_path
      )
      or string.format(
        "[编排器自动汇报 · 待验收] 全部子任务已合流，请立即阅读 %s 向用户汇报验收总结并询问推回与清理方式。",
        brief_path
      )
  else
    local tdir_hint = waiting_tid and state.task_dir(rdir, waiting_tid) or rdir
    local rnd = tostring((waiting_task and waiting_task.round) or 1)
    local resolve_hint
    if st.waiting_kind == "budget" then
      resolve_hint = "- 恢复执行命令: `wf resolve run_dir=" .. rdir .. " action=extend_budget`（追加一份原额度并继续被拦下的步骤，或 `abort` 终止）"
    elseif st.waiting_kind == "acceptance_failed" then
      if delivery.is_branch_error_acceptance(st) or not delivery.gate_allows_action(st, "accept") then
        resolve_hint = "- 恢复执行命令: 请先修复 clone 检出分支或清理 docs_dir 以外的未提交改动，再执行 `wf resolve run_dir=" .. rdir .. " action=retry`（或 `action=abort` 终止；当前状态不支持 accept）"
      else
        resolve_hint = "- 恢复执行命令: `wf resolve run_dir=" .. rdir .. " action=retry`（重跑全量验收测试）、`action=accept`（接受失败现状并继续汇总/交付，将记录在 state 与汇总报告中）或 `action=abort`（终止）"
      end
    elseif st.waiting_kind == "summary_failed" then
      resolve_hint = "- 恢复执行命令: `wf resolve run_dir=" .. rdir .. " action=retry`（重跑汇总生成与归档）、`action=accept`（接受无汇总现状并继续交付）或 `action=abort`（终止）"
    elseif st.waiting_kind == "partial_delivery" then
      resolve_hint = "- 恢复执行命令: `wf resolve run_dir=" .. rdir .. " action=retry`（重新派发被跳过的任务，可选 `tasks=T2,T3` 指定依赖闭合子集）、`action=accept`（确认接受部分交付并继续验收/推回）或 `action=abort`（终止）"
    elseif st.waiting_kind == "nothing_delivered" then
      resolve_hint = "- 恢复执行命令: `wf resolve run_dir=" .. rdir .. " action=retry`（重新派发被跳过的任务，可选 `tasks=T1,T2` 指定依赖闭合子集）或 `action=abort`（当前 0 个任务完成，不提供 accept）"
    elseif st.waiting_kind == "delivery_blocked" then
      resolve_hint = "- 恢复执行命令: `wf resolve run_dir=" .. rdir .. " action=retry`（重新执行全量验收与汇总）或 `action=abort`（终止）"
    else
      resolve_hint = "- 恢复执行命令: `wf resolve run_dir=" .. rdir .. " action=unfreeze`（或 `extend_budget` / `retry` / `accept` / `fallback profile=<name>` / `skip` / `escalate` / `abort`）"
    end
    util.atomic_write(brief_path, table.concat({
      string.format("# 编排器自动汇报 · 子任务 %s (第 %s 轮) 暂停于闸门 [%s]", tostring(waiting_tid or "当前需求"), rnd, tostring(st.waiting_kind or "gate")),
      "",
      "- 暂停原因: " .. tostring(st.waiting_reason or ""),
      "- 状态文件: `" .. state.state_path(rdir) .. "`",
      "- 任务产物目录: `" .. tdir_hint .. "`（含 `review-" .. rnd .. ".json`、`triage-" .. rnd .. ".json`、`test-" .. rnd .. ".log`）",
      "- Spec / Plan 路径: `" .. rdir .. "/01-spec.md`、`" .. rdir .. "/02-plan.json`",
      resolve_hint,
      "",
      "请立即只读检查上述产物，用简洁直白的中文向用户汇报进度与卡点，给出清晰的 A / B 可选方案（标出推荐项）请用户直接回复拍板；用户回复后由你直接代为修改 Spec/Plan（如需）并执行 `wf resolve` 恢复流水线，勿让用户自己敲命令。",
    }, "\n") .. "\n")
    msg = string.format(
      "[编排器自动汇报 · 需请示拍板] 任务 %s 暂停于 [%s]，请立即阅读 %s 向用户说明原因并给 A/B 方案请示拍板，用户回复后代为执行恢复。",
      tostring(waiting_tid or "RUN"),
      tostring(st.waiting_kind or "gate"),
      brief_path
    )
  end

  return deliver_verified_to_discuss(
    cfg,
    rdir,
    st,
    notify_key,
    msg,
    "notified Discuss conductor of waiting gate: " .. tostring(st.waiting_kind)
  )
end

-- Push final unattended completion report into Discuss once local push-back & summary have both completed!
function M.notify_conductor_completion(cfg, rdir, st)
  if not st or not st.pending_completion_notify then return false end
  if not (cfg and cfg.settings and cfg.settings.notify_conductor_on_gate ~= false and cfg.settings.auto_prompt_on_complete ~= false) then
    st.pending_completion_notify = false
    return false
  end

  local hdir = M.handoff_dir(rdir)
  util.mkdir_p(hdir)
  local done_brief = util.join_path(hdir, "latest-completion.md")
  local stats = dag.completion_stats(st)
  local is_partial = (stats.skipped > 0)
  local title_line = is_partial
    and string.format("# 编排器自动汇报 · 部分交付已完成并推回原仓库（完成 %d/%d，跳过 %d）", stats.done, stats.total, stats.skipped)
    or "# 编排器自动汇报 · 已全部完成并推回原仓库"
  local brief_lines = {
    title_line,
    "",
    "- 已推回本地分支: `" .. tostring(st.branch or "-") .. "`",
    "- 原仓库路径: `" .. tostring(st.origin_repo or "-") .. "`（原仓库当前检出分支与工作区未改动）",
    "- 验收汇总报告: `" .. tostring(st.summary_path or "(无，已由用户确认接受)") .. "`",
    "- 状态文件: `" .. state.state_path(rdir) .. "`",
  }
  if is_partial then
    brief_lines[#brief_lines + 1] = string.format("- 部分交付说明: 已完成 %d 个任务，跳过 %d 个任务 (%s)", stats.done, stats.skipped, table.concat(stats.skipped_ids, ", "))
  end
  if type(st.acceptance) == "table" and st.acceptance.status == "not_configured" then
    brief_lines[#brief_lines + 1] = "- 全量验收测试: 未配置全量测试 (project.toml 未设置 test_cmd)"
  elseif type(st.acceptance) == "table" and st.acceptance.ok == false then
    brief_lines[#brief_lines + 1] = "- 全量验收测试: 失败/异常（用户已确认 accept 继续交付）"
  end
  brief_lines[#brief_lines + 1] = "- 原仓库合并指令: `git merge --no-ff " .. tostring(st.branch or "-") .. "`"
  brief_lines[#brief_lines + 1] = "- 可选清理命令: `wf cleanup run_dir=" .. rdir .. " mode=clone`（保留审计日志）或 `mode=all`（全删）"
  brief_lines[#brief_lines + 1] = ""
  brief_lines[#brief_lines + 1] = "请阅读验收汇总报告后向用户清晰通报完成摘要、测试结果、被驳回审查意见备案以及合并命令，并询问用户是否需要代为清理临时目录。"
  util.atomic_write(done_brief, table.concat(brief_lines, "\n") .. "\n")

  local notify_key = "done:" .. tostring(st.branch or st.run_id or "")
  local msg = is_partial
    and string.format(
      "[编排器自动汇报 · 部分交付已完成] 分支 %s（完成 %d/%d，跳过 %d）已自动推回原仓库，请立即阅读 %s 向用户通报验收总结并询问是否清理临时目录。",
      tostring(st.branch or "-"), stats.done, stats.total, stats.skipped, done_brief
    )
    or string.format(
      "[编排器自动汇报 · 已全部完成] 分支 %s 已自动推回原仓库，请立即阅读 %s 向用户通报验收总结并询问是否清理临时目录。",
      tostring(st.branch or "-"),
      done_brief
    )

  local ok = deliver_verified_to_discuss(
    cfg,
    rdir,
    st,
    notify_key,
    msg,
    "notified Discuss conductor of unattended completion & push-back"
  )
  local ns = st.conductor_notify_state
  if (type(ns) == "table" and ns.key == notify_key and ns.confirmed) or st.last_fallback_alert_key == ("nodiscuss:" .. notify_key) then
    st.pending_completion_notify = false
    state.save(rdir, st)
  end
  return ok
end

return M
