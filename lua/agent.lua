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

-- Detect 0-token pre-execution transport / handshake network blips (e.g. AGY `loadCodeAssist: EOF`,
-- TLS handshake timeout, connection reset) where the CLI failed to reach the server before executing
-- any tool or turn. Returns `true, matched_pattern` ONLY when zero tool/step activity occurred.
function M.check_transient_network_error(_tool, text)
  if type(text) ~= "string" or text == "" then return false end
  local low = text:lower()
  -- Never treat a mid-turn failure (after tool calls / edits / commands already started) as a 0-token startup blip
  if low:find('"step_update"', 1, true)
    or low:find('"tool_use"', 1, true)
    or low:find('"command_execution"', 1, true)
    or low:find('"file_change"', 1, true)
    or low:find('"web_search"', 1, true)
  then
    return false
  end
  local direct_patterns = {
    "loadcodeassist",
    "eligibility check failed",
    "tls handshake timeout",
    "connection reset by peer",
    "econnreset",
    "econnrefused",
    "connection refused",
    "network issue connecting to the server",
    "temporary failure in name resolution",
    "eai_again",
    "no such host",
    "unexpected eof",
  }
  for _, pat in ipairs(direct_patterns) do
    if low:find(pat, 1, true) then
      return true, pat
    end
  end
  if low:find(": eof", 1, true) and (
    low:find("https://", 1, true)
    or low:find("http://", 1, true)
    or low:find("dial tcp", 1, true)
    or low:find("post ", 1, true)
    or low:find("get ", 1, true)
  ) then
    return true, "http_eof"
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

M.ARBITER_ROLES = { "plan_review", "review_arbiter" }

function M.is_arbiter_switch(role)
  return role == "arbiter"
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
  -- Hard zero-memory isolation for independent review & arbiter roles (`plan_review`, `review_arbiter`, `review`):
  -- EVEN IF the reviewer/arbiter uses the exact same model/provider as the interactive Conductor,
  -- NEVER inherit or persist a shared session ID / conversation memory!
  local force_fresh = (opts.fresh_session == true)
    or (role_cfg.fresh_session == true)
    or (role == "plan_review")
    or (role == "review_arbiter")
    or (role == "arbiter")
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

local function is_codex_stream_event(obj)
  if type(obj) ~= "table" or type(obj.type) ~= "string" then return false end
  local tp = obj.type
  return tp == "error"
    or util.starts_with(tp, "thread.")
    or util.starts_with(tp, "turn.")
    or util.starts_with(tp, "item.")
end

local function is_claude_stream_event(obj)
  if type(obj) ~= "table" or type(obj.type) ~= "string" then return false end
  local tp = obj.type
  return tp == "system"
    or tp == "assistant"
    or tp == "user"
    or tp == "result"
    or tp == "error"
    or tp == "stream_event"
end

local function decode_single_json_object(raw_log)
  if type(raw_log) ~= "string" then return nil end
  local trimmed = util.trim(raw_log)
  if trimmed == "" or trimmed:sub(1, 1) ~= "{" or trimmed:sub(-1) ~= "}" then
    return nil
  end
  local dok, obj = pcall(rex.json.decode, trimmed)
  if dok and type(obj) == "table" then
    return obj
  end
  return nil
end

local function is_claude_single_envelope(obj)
  if type(obj) ~= "table" then return false end
  return obj.is_error ~= nil
    or obj.structured_output ~= nil
    or type(obj.result) == "string"
    or (type(obj.session_id) == "string" and obj.session_id ~= "")
end

local function is_agy_single_envelope(obj)
  if type(obj) ~= "table" then return false end
  return (type(obj.conversation_id) == "string" and obj.conversation_id ~= "")
    or (type(obj.session_id) == "string" and obj.session_id ~= "")
    or obj.structured_output ~= nil
    or type(obj.response) == "string"
end

local function extract_error_string(v, fallback)
  if type(v) == "string" and util.trim(v) ~= "" then
    return util.trim(v)
  elseif type(v) == "table" then
    if type(v.message) == "string" and util.trim(v.message) ~= "" then
      return util.trim(v.message)
    elseif type(v.error) == "string" and util.trim(v.error) ~= "" then
      return util.trim(v.error)
    elseif type(v.type) == "string" and util.trim(v.type) ~= "" then
      return util.trim(v.type)
    elseif #v > 0 then
      local parts = {}
      for _, item in ipairs(v) do
        parts[#parts + 1] = tostring(item)
      end
      return table.concat(parts, "; ")
    end
  end
  return fallback
end

local function maybe_extract_structured(text)
  if type(text) ~= "string" or util.trim(text) == "" then return nil end
  local maybe = util.extract_json(text)
  if type(maybe) == "table" then return maybe end
  return nil
end

-- Extract session ID + final text/structured output + terminal ok/error status from tool raw log.
-- Strict terminal validation when stream events are present:
--   - agy: requires `result.status == "SUCCESS"`
--   - claude: requires `type == "result"` and not `is_error`
--   - codex: requires `turn.completed` or a non-empty output file (and no unrecovered error terminal)
-- When no stream events appear in raw_log, keeps legacy plain-text / single-object fallback.
function M.parse_output(tool, raw_log, output_file, fallback_session_id)
  local session_id = fallback_session_id
  local file_text = nil
  local result_text = nil
  local structured = nil
  local ok_out = true
  local err_out = nil

  if output_file and util.file_exists(output_file) then
    local ftext = util.read_file(output_file)
    if ftext and util.trim(ftext) ~= "" then
      file_text = ftext
    end
  end

  if type(raw_log) ~= "string" then
    if file_text then
      return {
        ok = true,
        error = nil,
        session_id = session_id,
        text = file_text,
        structured = maybe_extract_structured(file_text),
      }
    end
    return {
      ok = false,
      error = "empty output",
      session_id = session_id,
      text = nil,
      structured = nil,
    }
  end

  if tool == "codex" then
    local saw_stream = false
    local saw_turn_completed = false
    local saw_error = false
    local stream_err = nil
    local last_agent_msg = nil

    for _, line in ipairs(util.split_lines(raw_log)) do
      local t = util.trim(line)
      if t:sub(1, 1) == "{" then
        local dok, obj = pcall(rex.json.decode, t)
        if dok and type(obj) == "table" then
          if is_codex_stream_event(obj) then
            saw_stream = true
          end
          if obj.type == "thread.started" and obj.thread_id and obj.thread_id ~= "" then
            session_id = obj.thread_id
          elseif obj.type == "item.completed" and type(obj.item) == "table" then
            if obj.item.type == "agent_message" and type(obj.item.text) == "string" then
              last_agent_msg = obj.item.text
            end
          elseif obj.type == "turn.completed" then
            saw_turn_completed = true
            saw_error = false
            stream_err = nil
          elseif obj.type == "turn.failed" then
            saw_error = true
            saw_turn_completed = false
            stream_err = extract_error_string(obj.error or obj.message, "codex turn.failed")
          elseif obj.type == "error" then
            saw_error = true
            saw_turn_completed = false
            stream_err = extract_error_string(obj.error or obj.message, "codex stream error")
          end
        end
      end
    end

    if saw_stream then
      if saw_error and not saw_turn_completed then
        ok_out = false
        err_out = stream_err or "codex stream failed"
        result_text = nil
        structured = nil
      elseif saw_turn_completed then
        ok_out = true
        result_text = file_text or last_agent_msg or ""
        structured = maybe_extract_structured(result_text)
      elseif file_text then
        ok_out = true
        result_text = file_text
        structured = maybe_extract_structured(file_text)
      else
        ok_out = false
        err_out = "codex stream ended without turn.completed or output file"
        result_text = nil
        structured = nil
      end
    else
      ok_out = true
      result_text = file_text or raw_log
      structured = maybe_extract_structured(result_text)
    end

  elseif tool == "claude" then
    -- Supports both single-object JSON and `--output-format stream-json --verbose` NDJSON
    local saw_stream = false
    local saw_result = false
    local terminal_ok = false
    local terminal_err = nil
    local terminal_text = nil
    local terminal_structured = nil
    local assistant_text = nil
    local assistant_structured = nil

    for _, line in ipairs(util.split_lines(raw_log)) do
      local t = util.trim(line)
      if t:sub(1, 1) == "{" then
        local dok, obj = pcall(rex.json.decode, t)
        if dok and type(obj) == "table" and is_claude_stream_event(obj) then
          saw_stream = true
          if obj.session_id and obj.session_id ~= "" then
            session_id = obj.session_id
          end

          if obj.type == "assistant" and type(obj.message) == "table" and type(obj.message.content) == "table" then
            for _, c in ipairs(obj.message.content) do
              if type(c) == "table" then
                if c.type == "text" and type(c.text) == "string" and util.trim(c.text) ~= "" then
                  assistant_text = c.text
                elseif c.type == "tool_use" and c.name == "StructuredOutput" and type(c.input) == "table" then
                  assistant_structured = c.input
                end
              end
            end
          elseif obj.type == "result" then
            saw_result = true
            local is_err_subtype = type(obj.subtype) == "string"
              and (obj.subtype == "error" or util.starts_with(obj.subtype, "error"))
            if obj.is_error == true or is_err_subtype then
              terminal_ok = false
              terminal_err = extract_error_string(obj.error or obj.errors or obj.result, "claude result error")
              terminal_text = nil
              terminal_structured = nil
            else
              terminal_ok = true
              terminal_err = nil
              if obj.structured_output ~= nil then
                terminal_structured = obj.structured_output
              end
              if type(obj.result) == "string" then
                terminal_text = obj.result
              end
            end
          elseif obj.type == "error" then
            saw_result = true
            terminal_ok = false
            terminal_err = extract_error_string(obj.error or obj.message, "claude stream error")
            terminal_text = nil
            terminal_structured = nil
          end
        end
      end
    end

    if saw_stream then
      if saw_result and terminal_ok then
        ok_out = true
        structured = terminal_structured
        if structured == nil then
          structured = assistant_structured
        end
        if type(terminal_text) == "string" and util.trim(terminal_text) ~= "" then
          result_text = terminal_text
        elseif structured ~= nil then
          result_text = terminal_text or ""
        else
          result_text = file_text or assistant_text or terminal_text or ""
        end
        if structured == nil then
          structured = maybe_extract_structured(result_text)
        end
      else
        ok_out = false
        err_out = terminal_err or "claude stream ended without non-error result event"
        result_text = nil
        structured = nil
      end
    else
      local single_obj = decode_single_json_object(raw_log)
      if single_obj and is_claude_single_envelope(single_obj) then
        if single_obj.session_id and single_obj.session_id ~= "" then session_id = single_obj.session_id end
        local is_err_subtype = type(single_obj.subtype) == "string"
          and (single_obj.subtype == "error" or util.starts_with(single_obj.subtype, "error"))
        if single_obj.is_error == true or is_err_subtype then
          ok_out = false
          err_out = extract_error_string(single_obj.error or single_obj.errors or single_obj.result, "claude is_error=true")
          result_text = nil
          structured = nil
        else
          ok_out = true
          if single_obj.structured_output ~= nil then structured = single_obj.structured_output end
          if type(single_obj.result) == "string" then
            result_text = single_obj.result
          else
            result_text = file_text or ""
          end
          if structured == nil then
            structured = maybe_extract_structured(result_text)
          end
        end
      else
        ok_out = true
        result_text = file_text or raw_log
        structured = maybe_extract_structured(result_text)
      end
    end

  elseif tool == "agy" then
    -- Supports both single-object JSON and `--output-format stream-json` NDJSON (`{"event":"result","result":{...}}`)
    local saw_stream = false
    local terminal_ok = false
    local terminal_err = nil
    local terminal_text = nil
    local terminal_structured = nil

    for _, line in ipairs(util.split_lines(raw_log)) do
      local t = util.trim(line)
      if t:sub(1, 1) == "{" then
        local dok, obj = pcall(rex.json.decode, t)
        if dok and type(obj) == "table" and type(obj.event) == "string" then
          saw_stream = true
          if obj.conversation_id and obj.conversation_id ~= "" then session_id = obj.conversation_id end
          if obj.session_id and obj.session_id ~= "" then session_id = obj.session_id end

          if obj.event == "result" and type(obj.result) == "table" then
            local payload = obj.result
            if payload.conversation_id and payload.conversation_id ~= "" then session_id = payload.conversation_id end
            if payload.session_id and payload.session_id ~= "" then session_id = payload.session_id end
            if payload.status == "SUCCESS" then
              terminal_ok = true
              terminal_err = nil
              terminal_structured = payload.structured_output
              if type(payload.response) == "string" then
                terminal_text = payload.response
              elseif type(payload.result) == "string" then
                terminal_text = payload.result
              elseif type(payload.text) == "string" then
                terminal_text = payload.text
              else
                terminal_text = ""
              end
            else
              terminal_ok = false
              terminal_err = extract_error_string(
                payload.error,
                "agy result status=" .. tostring(payload.status)
              )
              terminal_text = nil
              terminal_structured = nil
            end
          elseif obj.event == "error" then
            terminal_ok = false
            terminal_err = extract_error_string(
              obj.error or (type(obj.result) == "table" and obj.result.error),
              "agy stream error"
            )
            terminal_text = nil
            terminal_structured = nil
          end
        end
      end
    end

    if saw_stream then
      if terminal_ok then
        ok_out = true
        structured = terminal_structured
        result_text = terminal_text or file_text or ""
        if structured == nil then
          structured = maybe_extract_structured(result_text)
        end
      else
        ok_out = false
        err_out = terminal_err or "agy stream ended without result.status=SUCCESS"
        result_text = nil
        structured = nil
      end
    else
      local single_obj = decode_single_json_object(raw_log)
      if single_obj and is_agy_single_envelope(single_obj) then
        if single_obj.conversation_id and single_obj.conversation_id ~= "" then session_id = single_obj.conversation_id end
        if single_obj.session_id and single_obj.session_id ~= "" then session_id = single_obj.session_id end
        if single_obj.status ~= nil and single_obj.status ~= "SUCCESS" then
          ok_out = false
          err_out = extract_error_string(single_obj.error, "agy status=" .. tostring(single_obj.status))
          result_text = nil
          structured = nil
        else
          ok_out = true
          if single_obj.structured_output ~= nil then structured = single_obj.structured_output end
          if type(single_obj.response) == "string" then
            result_text = single_obj.response
          elseif type(single_obj.result) == "string" then
            result_text = single_obj.result
          elseif type(single_obj.text) == "string" then
            result_text = single_obj.text
          else
            result_text = file_text or ""
          end
          if structured == nil then
            structured = maybe_extract_structured(result_text)
          end
        end
      else
        ok_out = true
        result_text = file_text or raw_log
        structured = maybe_extract_structured(result_text)
      end
    end

  else
    ok_out = true
    result_text = file_text or raw_log
    structured = maybe_extract_structured(result_text)
  end

  return {
    ok = ok_out,
    error = err_out,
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
