-- Agent adapter for Claude Code, Codex, and AGY.
-- Supports dynamic role->profile assignment, per-run/per-task overrides,
-- fallback chains, quota detection, session ID extraction, and headless->interactive escalation.

local util = require("util")

local M = {}

local function tool_bin(tool, profile)
  if profile and profile.bin and profile.bin ~= "" then
    return profile.bin
  end
  local env_key = "WF_BIN_" .. tostring(tool):upper()
  local override = os.getenv(env_key)
  if override and override ~= "" then
    return override
  end
  return tool
end

-- Resolve effective profile for a role given:
--   task.override > state.overrides[role] > cfg.roles[role].profile > fallback_chain
function M.resolve_profile(cfg, st, role, task, opts)
  opts = opts or {}
  local role_cfg = cfg.roles and cfg.roles[role]
  if not role_cfg then return nil, "unknown role: " .. tostring(role) end

  local function materialize(spec, source)
    if type(spec) == "string" then
      local p = cfg.profiles and cfg.profiles[spec]
      if not p then return nil, "unknown profile: " .. spec end
      local out = util.deepcopy(p)
      out.name = spec
      out.source = source
      return out
    elseif type(spec) == "table" then
      local out = util.deepcopy(spec)
      out.name = out.name or (tostring(out.tool) .. ":" .. tostring(out.model))
      out.source = source
      return out
    end
    return nil, "invalid profile spec"
  end

  local exhausted = (st and st.exhausted_profiles) or {}
  local is_cond_role = (role == "discuss" or role == "plan" or role == "triage" or role == "summary")
  local allow_auto_fb = (opts.allow_fallback == true)
    or (is_cond_role and (cfg.settings and cfg.settings.auto_fallback_conductor_quota == true))
    or ((not is_cond_role) and (cfg.settings and cfg.settings.auto_fallback_on_quota == true))

  -- Candidate order
  local cands = {}
  if opts.profile_name then
    cands[#cands + 1] = { spec = opts.profile_name, source = "explicit" }
  end
  if task and task.override then
    cands[#cands + 1] = { spec = task.override, source = "task_override" }
  end
  if st and st.overrides and st.overrides[role] then
    cands[#cands + 1] = { spec = st.overrides[role], source = "run_override" }
  end
  if task and task.profile and (role == "code_complex" or role == "code_simple") then
    cands[#cands + 1] = { spec = task.profile, source = "task_plan" }
  end
  cands[#cands + 1] = { spec = role_cfg.profile, source = "role_default" }
  if allow_auto_fb then
    for _, fb in ipairs(role_cfg.fallback or {}) do
      cands[#cands + 1] = { spec = fb, source = "fallback" }
    end
  end

  local first_err
  for idx, c in ipairs(cands) do
    local prof, err = materialize(c.spec, c.source)
    if prof then
      if not exhausted[prof.name] or opts.ignore_exhausted then
        return prof
      end
      -- Strict no-auto-downgrade: when `allow_auto_fb` is false, the highest-priority designated
      -- profile for this role/task MUST NOT silently fall down to a weaker/different profile!
      if not allow_auto_fb and idx == 1 then
        local ex = exhausted[prof.name]
        local retry_note = (type(ex) == "table" and ex.retry_after) and (" (retry at " .. tostring(ex.retry_after) .. ")") or ""
        return nil, string.format(
          "role '%s' model '%s' (%s/%s%s) quota exhausted%s — halted without automatic downgrade",
          tostring(role),
          tostring(prof.name),
          tostring(prof.tool),
          tostring(prof.model),
          prof.effort and ("/" .. tostring(prof.effort)) or "",
          retry_note
        )
      end
    else
      first_err = first_err or err
    end
  end

  return nil, first_err or ("all candidate profiles exhausted for role: " .. role)
end

function M.next_fallback(cfg, st, role, current_profile_name)
  local role_cfg = cfg.roles and cfg.roles[role]
  if not role_cfg then return nil end
  local exhausted = (st and st.exhausted_profiles) or {}
  local seen = {}
  local list = { role_cfg.profile }
  for _, fb in ipairs(role_cfg.fallback or {}) do list[#list + 1] = fb end
  for _, name in ipairs(list) do
    if not seen[name] then
      seen[name] = true
      if name ~= current_profile_name and not exhausted[name] and cfg.profiles[name] then
        return name
      end
    end
  end
  return nil
end

function M.check_quota_text(cfg, tool, text)
  if type(text) ~= "string" or text == "" then return false end
  local low = text:lower()
  local patterns = cfg.quota_patterns and cfg.quota_patterns[tool]
  if type(patterns) ~= "table" then return false end
  for _, pat in ipairs(patterns) do
    if low:find(pat:lower(), 1, true) then
      local retry_after = text:match("[Tt]ry again at%s+([^\r\n]+)")
        or text:match("[Rr]esets? at%s+([^\r\n]+)")
      return true, pat, retry_after
    end
  end
  return false
end

-- Preflight AGY usage check (non-blocking if auth times out in headless env)
function M.preflight_quota(cfg, profile)
  if profile.tool ~= "agy" then return { ok = true } end
  if not (cfg.settings and cfg.settings.check_agy_usage) then return { ok = true } end
  local bin = tool_bin("agy", profile)
  local r = rex.exec({ bin, "usage" }, { timeout = 10 })
  if not r or not r.ok then
    -- Do not deadlock on auth timeout in non-interactive subshells; log warning instead.
    return {
      ok = true,
      warning = "agy usage unavailable: " .. util.trim((r and (r.stderr ~= "" and r.stderr or r.stdout)) or "timeout"),
    }
  end
  local pct = r.stdout:match("(%d+)%%")
  local min_pct = (cfg.settings and cfg.settings.agy_min_quota_pct) or 1
  if pct and tonumber(pct) < min_pct then
    return { ok = false, exhausted = true, reason = "agy quota low: " .. pct .. "%" }
  end
  return { ok = true, raw = r.stdout }
end

local function load_instructions(cfg, role)
  local role_cfg = cfg.roles and cfg.roles[role]
  if not role_cfg or not role_cfg.instructions then return "" end
  local path = util.join_path(cfg._repo_root, role_cfg.instructions)
  local content = util.read_file(path)
  return content or ""
end

function M.compose_prompt(cfg, role, body)
  local instr = load_instructions(cfg, role)
  if instr ~= "" then
    return instr .. "\n\n---\n\n" .. body
  end
  return body
end

-- Build exact argv for headless invocation (verified against claude 2.1.358, codex 0.180.0, agy 1.6.5)
function M.build_headless_cmd(cfg, profile, role, opts)
  -- opts: cwd, add_dirs, prompt, session_id, schema_path, output_file, timeout_seconds, access, fresh_session
  local bin = tool_bin(profile.tool, profile)
  local role_cfg = cfg.roles[role] or {}
  local access = opts.access or role_cfg.access or "read-only"
  local add_dirs = opts.add_dirs or {}
  local prompt = opts.prompt or ""
  local argv = { bin }
  -- Hard zero-memory isolation for independent review roles (`plan_review`, `review`):
  -- EVEN IF the reviewer uses the exact same model/provider as the interactive Conductor,
  -- NEVER inherit or persist a shared session ID / conversation memory!
  local force_fresh = (opts.fresh_session == true)
    or (role_cfg.fresh_session == true)
    or (role == "plan_review")
    or (role == "review")
  local session_id = (not force_fresh) and opts.session_id or nil

  if profile.tool == "claude" then
    argv[#argv + 1] = "-p"
    argv[#argv + 1] = "--model"
    argv[#argv + 1] = profile.model
    if profile.effort and profile.effort ~= "" then
      argv[#argv + 1] = "--effort"
      argv[#argv + 1] = profile.effort
    end
    argv[#argv + 1] = "--permission-mode"
    argv[#argv + 1] = (access == "write") and (profile.permission_mode_headless or "acceptEdits") or "plan"
    if access == "read-only" then
      argv[#argv + 1] = "--tools"
      argv[#argv + 1] = "Read,Grep,Glob"
    end
    argv[#argv + 1] = "--setting-sources"
    argv[#argv + 1] = "project,local"
    argv[#argv + 1] = "--output-format"
    argv[#argv + 1] = "stream-json"
    argv[#argv + 1] = "--verbose"
    if force_fresh then
      argv[#argv + 1] = "--no-session-persistence"
    else
      session_id = session_id or util.uuid()
      argv[#argv + 1] = "--session-id"
      argv[#argv + 1] = session_id
    end
    if opts.schema_path and util.file_exists(opts.schema_path) then
      local schema_text = util.read_file(opts.schema_path)
      if schema_text then
        argv[#argv + 1] = "--json-schema"
        argv[#argv + 1] = util.trim(schema_text)
      end
    end
    for _, d in ipairs(add_dirs) do
      argv[#argv + 1] = "--add-dir"
      argv[#argv + 1] = d
    end
    -- CRITICAL: `--add-dir` is variadic; ALWAYS terminate options with `--` before prompt!
    argv[#argv + 1] = "--"
    argv[#argv + 1] = prompt

  elseif profile.tool == "codex" then
    argv[#argv + 1] = "exec"
    argv[#argv + 1] = "-m"
    argv[#argv + 1] = profile.model
    if profile.effort and profile.effort ~= "" then
      argv[#argv + 1] = "--effort"
      argv[#argv + 1] = profile.effort
    end
    argv[#argv + 1] = "-s"
    argv[#argv + 1] = (access == "write") and "workspace-write" or "read-only"
    argv[#argv + 1] = "--json"
    for _, d in ipairs(add_dirs) do
      argv[#argv + 1] = "--add-dir"
      argv[#argv + 1] = d
    end
    if opts.schema_path and util.file_exists(opts.schema_path) then
      argv[#argv + 1] = "--output-schema"
      argv[#argv + 1] = opts.schema_path
    end
    if opts.output_file then
      argv[#argv + 1] = "-o"
      argv[#argv + 1] = opts.output_file
    end
    argv[#argv + 1] = prompt

  elseif profile.tool == "agy" then
    argv[#argv + 1] = "--model"
    argv[#argv + 1] = profile.model
    argv[#argv + 1] = "--mode"
    argv[#argv + 1] = (access == "write") and (profile.mode_headless or "accept-edits") or "plan"
    argv[#argv + 1] = "--output-format"
    argv[#argv + 1] = "stream-json"
    if opts.timeout_seconds and opts.timeout_seconds > 0 then
      argv[#argv + 1] = "--print-timeout"
      argv[#argv + 1] = tostring(math.floor(opts.timeout_seconds)) .. "s"
    end
    if opts.schema_path and util.file_exists(opts.schema_path) then
      argv[#argv + 1] = "--json-schema"
      argv[#argv + 1] = opts.schema_path
    end
    if opts.cwd and opts.cwd ~= "" then
      local settings_json = rex.json.encode({ trustedWorkspaces = { opts.cwd } })
      argv[#argv + 1] = "--settings"
      argv[#argv + 1] = settings_json
    end
    for _, d in ipairs(add_dirs) do
      argv[#argv + 1] = "--add-dir"
      argv[#argv + 1] = d
    end
    -- CRITICAL: `-p` takes prompt as flag value (`-p=<prompt>`), NOT as boolean switch!
    argv[#argv + 1] = "-p=" .. prompt
  else
    return nil, "unsupported tool: " .. tostring(profile.tool)
  end

  return argv, nil, session_id
end

-- Build exact argv for interactive TUI (Stage 1-2 discuss OR escalated failure debug)
function M.build_interactive_cmd(profile, opts)
  -- opts: cwd, add_dirs, prompt, resume_session_id
  local bin = tool_bin(profile.tool, profile)
  local add_dirs = opts.add_dirs or {}
  local argv = { bin }
  local resume_id = opts.resume_session_id

  if profile.tool == "claude" then
    if resume_id and resume_id ~= "" then
      argv[#argv + 1] = "--resume"
      argv[#argv + 1] = resume_id
    end
    argv[#argv + 1] = "--model"
    argv[#argv + 1] = profile.model
    if profile.effort and profile.effort ~= "" then
      argv[#argv + 1] = "--effort"
      argv[#argv + 1] = profile.effort
    end
    argv[#argv + 1] = "--permission-mode"
    argv[#argv + 1] = profile.permission_mode_interactive or "auto"
    for _, d in ipairs(add_dirs) do
      argv[#argv + 1] = "--add-dir"
      argv[#argv + 1] = d
    end
    if opts.prompt and opts.prompt ~= "" then
      argv[#argv + 1] = "--"
      argv[#argv + 1] = opts.prompt
    end

  elseif profile.tool == "codex" then
    if resume_id and resume_id ~= "" then
      argv[#argv + 1] = "resume"
      argv[#argv + 1] = "--include-non-interactive"
      argv[#argv + 1] = resume_id
    end
    argv[#argv + 1] = "-m"
    argv[#argv + 1] = profile.model
    if profile.effort and profile.effort ~= "" then
      argv[#argv + 1] = "--effort"
      argv[#argv + 1] = profile.effort
    end
    if not resume_id then
      argv[#argv + 1] = "--" .. (profile.interactive_approve or "approve-for-me")
    end
    if opts.cwd and opts.cwd ~= "" then
      argv[#argv + 1] = "-c"
      argv[#argv + 1] = string.format('projects={"%s"={trust_level="trusted"}}', opts.cwd)
    end
    for _, d in ipairs(add_dirs) do
      argv[#argv + 1] = "--add-dir"
      argv[#argv + 1] = d
    end
    if opts.prompt and opts.prompt ~= "" then
      argv[#argv + 1] = opts.prompt
    end

  elseif profile.tool == "agy" then
    if resume_id and resume_id ~= "" then
      argv[#argv + 1] = "--conversation"
      argv[#argv + 1] = resume_id
    end
    argv[#argv + 1] = "--model"
    argv[#argv + 1] = profile.model
    argv[#argv + 1] = "--mode"
    argv[#argv + 1] = profile.mode_interactive or "auto"
    if opts.cwd and opts.cwd ~= "" then
      local settings_json = rex.json.encode({ trustedWorkspaces = { opts.cwd } })
      argv[#argv + 1] = "--settings"
      argv[#argv + 1] = settings_json
    end
    for _, d in ipairs(add_dirs) do
      argv[#argv + 1] = "--add-dir"
      argv[#argv + 1] = d
    end
    if opts.prompt and opts.prompt ~= "" then
      argv[#argv + 1] = "-i"
      argv[#argv + 1] = opts.prompt
    end
  else
    return nil, "unsupported tool: " .. tostring(profile.tool)
  end

  return argv
end

-- Extract session ID + final text/structured output from tool raw log
function M.parse_output(tool, raw_log, output_file, fallback_session_id)
  local session_id = fallback_session_id
  local result_text = nil
  local structured = nil

  if output_file and util.file_exists(output_file) then
    local ftext = util.read_file(output_file)
    if ftext and util.trim(ftext) ~= "" then
      result_text = ftext
    end
  end

  if type(raw_log) ~= "string" then
    return { session_id = session_id, text = result_text, structured = structured }
  end

  if tool == "codex" then
    local last_agent_msg = nil
    for _, line in ipairs(util.split_lines(raw_log)) do
      local t = util.trim(line)
      if t:sub(1, 1) == "{" then
        local obj = rex.json.decode(t)
        if type(obj) == "table" then
          if obj.type == "thread.started" and obj.thread_id then
            session_id = obj.thread_id
          elseif obj.type == "item.completed" and type(obj.item) == "table" then
            if obj.item.type == "agent_message" and type(obj.item.text) == "string" then
              last_agent_msg = obj.item.text
            end
          end
        end
      end
    end
    if not result_text and last_agent_msg then
      result_text = last_agent_msg
    end

  elseif tool == "claude" then
    -- Supports both single-object JSON and `--output-format stream-json --verbose` NDJSON
    local last_text = nil
    for _, line in ipairs(util.split_lines(raw_log)) do
      local t = util.trim(line)
      if t:sub(1, 1) == "{" then
        local ok, obj = pcall(rex.json.decode, t)
        if ok and type(obj) == "table" then
          if obj.session_id and obj.session_id ~= "" then session_id = obj.session_id end
          if obj.structured_output ~= nil then structured = obj.structured_output end
          if type(obj.result) == "string" and not result_text then
            result_text = obj.result
          end
          if obj.type == "assistant" and type(obj.message) == "table" and type(obj.message.content) == "table" then
            for _, c in ipairs(obj.message.content) do
              if type(c) == "table" then
                if c.type == "text" and type(c.text) == "string" and util.trim(c.text) ~= "" then
                  last_text = c.text
                elseif c.type == "tool_use" and c.name == "StructuredOutput" and type(c.input) == "table" and structured == nil then
                  structured = c.input
                end
              end
            end
          end
        end
      end
    end
    if not result_text and last_text then result_text = last_text end
    if not structured and not result_text then
      local obj = util.extract_json(raw_log)
      if type(obj) == "table" then
        if obj.session_id then session_id = obj.session_id end
        if obj.structured_output ~= nil then structured = obj.structured_output end
        if type(obj.result) == "string" then result_text = obj.result end
      end
    end

  elseif tool == "agy" then
    -- Supports both single-object JSON and `--output-format stream-json` NDJSON (`{"event":"result","result":{...}}`)
    for _, line in ipairs(util.split_lines(raw_log)) do
      local t = util.trim(line)
      if t:sub(1, 1) == "{" then
        local ok, obj = pcall(rex.json.decode, t)
        if ok and type(obj) == "table" then
          if obj.conversation_id and obj.conversation_id ~= "" then session_id = obj.conversation_id end
          if obj.session_id and obj.session_id ~= "" then session_id = obj.session_id end
          local payload = (obj.event == "result" and type(obj.result) == "table") and obj.result or obj
          if payload.conversation_id and payload.conversation_id ~= "" then session_id = payload.conversation_id end
          if payload.session_id and payload.session_id ~= "" then session_id = payload.session_id end
          if payload.structured_output ~= nil then structured = payload.structured_output end
          if type(payload.response) == "string" and payload.response ~= "" and not result_text then
            result_text = payload.response
          elseif type(payload.result) == "string" and payload.result ~= "" and not result_text then
            result_text = payload.result
          elseif type(payload.text) == "string" and payload.text ~= "" and not result_text then
            result_text = payload.text
          end
        end
      end
    end
    if not structured and not result_text then
      local obj = util.extract_json(raw_log)
      if type(obj) == "table" then
        if obj.conversation_id then session_id = obj.conversation_id end
        if obj.structured_output ~= nil then structured = obj.structured_output end
        if type(obj.response) == "string" then result_text = obj.response end
      end
    end
  end

  if not result_text then
    result_text = raw_log
  end
  if structured == nil and result_text then
    local maybe = util.extract_json(result_text)
    if type(maybe) == "table" then
      structured = maybe
    end
  end

  return {
    session_id = session_id,
    text = result_text,
    structured = structured,
  }
end

-- Wrap argv in bin/wf-wrap so every Rex pane reports OSC 7501 & atomic meta.json
function M.wrap_command(cfg, wrap_opts, child_argv)
  local wrap_bin = util.join_path(cfg._repo_root, "bin", "wf-wrap")
  local argv = {
    wrap_bin,
    "--role", wrap_opts.role or "worker",
    "--title", wrap_opts.title or "wf",
  }
  if wrap_opts.task_id and wrap_opts.task_id ~= "" then
    argv[#argv + 1] = "--task"
    argv[#argv + 1] = wrap_opts.task_id
  end
  if wrap_opts.meta_path then
    argv[#argv + 1] = "--meta"
    argv[#argv + 1] = wrap_opts.meta_path
  end
  if wrap_opts.log_path then
    argv[#argv + 1] = "--log"
    argv[#argv + 1] = wrap_opts.log_path
  end
  if wrap_opts.cwd then
    argv[#argv + 1] = "--cwd"
    argv[#argv + 1] = wrap_opts.cwd
  end
  if wrap_opts.timeout_seconds and wrap_opts.timeout_seconds > 0 then
    argv[#argv + 1] = "--timeout"
    argv[#argv + 1] = tostring(math.floor(wrap_opts.timeout_seconds))
  end
  if wrap_opts.interactive then
    argv[#argv + 1] = "--interactive"
  elseif wrap_opts.pretty ~= false then
    argv[#argv + 1] = "--pretty"
  end
  argv[#argv + 1] = "--"
  for _, a in ipairs(child_argv) do
    argv[#argv + 1] = a
  end
  return argv
end

return M
