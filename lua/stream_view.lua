-- Real-time human-readable NDJSON stream formatter for coding worker panes.
-- Supports all 3 headless CLIs:
--   1. AGY   (`agy --output-format stream-json`)
--   2. Claude (`claude -p --output-format stream-json --verbose`)
--   3. Codex (`codex exec --json`)
-- Raw NDJSON is preserved intact in `$log_path` (via `tee` in `bin/wf-wrap`) while
-- the visible Rex worker tab renders clean, colorized step-by-step live actions!

local util = require("util")

local M = {}

local C = {
  reset  = "\27[0m",
  bold   = "\27[1m",
  dim    = "\27[2m",
  cyan   = "\27[36m",
  bcyan  = "\27[1;36m",
  green  = "\27[32m",
  bgreen = "\27[1;32m",
  yellow = "\27[1;33m",
  red    = "\27[1;31m",
  blue   = "\27[34m",
}

local function paint(s, col)
  if not col or not C[col] then return s end
  return C[col] .. s .. C.reset
end

local function one_line(s, max_bytes)
  if type(s) ~= "string" then return "" end
  local clean = util.trim((s:gsub("[\r\n\t]+", " ")))
  max_bytes = max_bytes or 180
  if #clean > max_bytes then
    local cut = max_bytes
    while cut > 0 and clean:byte(cut + 1) and clean:byte(cut + 1) >= 0x80 and clean:byte(cut + 1) < 0xC0 do
      cut = cut - 1
    end
    clean = clean:sub(1, cut) .. "…"
  end
  return clean
end

local function short_path(path, cwd)
  if type(path) ~= "string" or path == "" then return "-" end
  if type(cwd) == "string" and cwd ~= "" then
    local prefix = cwd:gsub("/+$", "") .. "/"
    if util.starts_with(path, prefix) then
      return path:sub(#prefix + 1)
    end
  end
  local home = os.getenv("HOME") or ""
  if home ~= "" and util.starts_with(path, home .. "/") then
    return "~/" .. path:sub(#home + 2)
  end
  return path
end

local function clean_shell_cmd(cmd)
  if type(cmd) ~= "string" then return "" end
  local c = util.trim(cmd)
  -- Strip `/bin/zsh -lc '...'` or `/bin/sh -c "..."` wrapper added by Codex/Claude
  local inner_sq = c:match("^/bin/z?sh%s+%-[l]?c%s+'(.*)'$")
  if inner_sq then c = inner_sq end
  local inner_dq = c:match('^/bin/z?sh%s+%-[l]?c%s+"(.*)"$')
  if inner_dq then c = inner_dq end
  return one_line(c, 180)
end

local function last_nonempty_line(s, max_bytes)
  if type(s) ~= "string" or s == "" then return nil end
  local lines = util.split_lines(s)
  for i = #lines, 1, -1 do
    local t = util.trim(lines[i])
    if t ~= "" then
      return one_line(t, max_bytes or 140)
    end
  end
  return nil
end

local function format_agy(obj, cwd)
  local ev = obj.event
  if ev == "init" then
    local info = obj.init or {}
    local model = tostring(info.model or "agy")
    local dir = short_path(info.cwd or cwd, nil)
    return {
      kind = "init",
      summary = "会话已连接 (" .. model .. ")",
      display = paint("● AGY 会话已连接", "bcyan") .. paint(string.format(" · 模型: %s · 目录: %s", model, dir), "dim"),
    }
  elseif ev == "step_update" then
    local su = obj.step_update or {}
    if su.step_type == "agent_response" and su.state == "DONE" then
      local dur = tonumber(su.duration_seconds)
      local u = su.usage or {}
      local think_t = tonumber(u.thinking_tokens) or 0
      local out_t = tonumber(u.output_tokens) or 0
      local dur_s = dur and string.format("%.1fs", dur) or "-"
      local plain = string.format("思考规划完成 (%s, thinking=%d tok)", dur_s, think_t)
      return {
        kind = "thinking",
        summary = plain,
        display = paint(string.format("💭 思考与规划 (%s · thinking=%d, output=%d tokens)", dur_s, think_t, out_t), "dim"),
      }
    elseif su.step_type == "tool" then
      local tname = tostring(su.tool_name or (su.tool_info and su.tool_info.name) or "tool")
      local params = (su.tool_info and su.tool_info.parameters) or {}
      if su.state == "ACTIVE" then
        local plain, disp
        if tname == "read_file" or tname == "view_file" then
          local p = short_path(params.Path or params.AbsolutePath, cwd)
          local range = (params.StartLine or params.EndLine)
            and string.format(" (L%s-%s)", tostring(params.StartLine or 1), tostring(params.EndLine or "end"))
            or ""
          plain = "读取 " .. p .. range
          disp = paint("📖 读取文件: ", "cyan") .. p .. paint(range, "dim")
        elseif tname == "edit_file" or tname == "multi_replace_file_content" or tname == "sed_file" then
          local p = short_path(params.Path or params.TargetFile, cwd)
          plain = "修改 " .. p
          disp = paint("✏️  修改文件: ", "yellow") .. paint(p, "bold")
        elseif tname == "write_file" then
          local p = short_path(params.Path or params.TargetFile, cwd)
          plain = "写入 " .. p
          disp = paint("📝 写入文件: ", "yellow") .. paint(p, "bold")
        elseif tname == "run_command" then
          local c = clean_shell_cmd(params.CommandLine or "")
          plain = "执行: " .. c
          disp = paint("💻 执行命令: ", "bcyan") .. c
        elseif tname == "grep_search" then
          local q = one_line(tostring(params.Query or ""), 80)
          local sp = params.SearchPath and (" (" .. short_path(params.SearchPath, cwd) .. ")") or ""
          plain = "搜索 " .. q
          disp = paint("🔍 搜索代码: ", "cyan") .. q .. paint(sp, "dim")
        elseif tname == "find_by_name" or tname == "list_dir" then
          local dp = short_path(params.SearchDirectory or params.DirectoryPath or cwd, cwd)
          plain = "浏览目录 " .. dp
          disp = paint("📂 浏览目录: ", "cyan") .. dp
        else
          plain = "调用 " .. tname
          disp = paint("🔧 调用工具: ", "cyan") .. tname
        end
        return { kind = "tool", summary = plain, display = disp }
      elseif su.state == "DONE" then
        local dur = tonumber(su.duration_seconds)
        local dur_s = dur and string.format("%.1fs", dur) or nil
        local out_line = last_nonempty_line(su.tool_info and su.tool_info.output, 130)
        if out_line or dur_s then
          local suffix = (dur_s and ("(" .. dur_s .. ") ") or "") .. (out_line or "")
          return {
            kind = "tool_done",
            summary = nil,
            display = paint("   └─ ✓ " .. suffix, "dim"),
          }
        end
      end
    end
  elseif ev == "result" then
    local res = obj.result or {}
    if res.status == "ERROR" then
      local em = tostring(res.error or "unknown error")
      return {
        kind = "error",
        summary = "执行出错: " .. one_line(em, 80),
        display = paint("✗ 执行出错: " .. em, "red"),
      }
    end
    local dur = tonumber(res.duration_seconds)
    local hdr = string.format("\n── 执行完成%s ──", dur and string.format(" (耗时 %.1fs)", dur) or "")
    local body = util.trim(tostring(res.response or ""))
    return {
      kind = "result",
      summary = "执行完成，正在提交校验",
      display = paint(hdr, "bgreen") .. (body ~= "" and ("\n" .. body) or ""),
    }
  end
  return nil
end

local function format_codex(obj, cwd)
  local tp = obj.type
  if tp == "thread.started" then
    local tid = tostring(obj.thread_id or "")
    return {
      kind = "init",
      summary = "Codex 会话已连接",
      display = paint("● Codex 会话已连接", "bcyan") .. paint(" · thread: " .. tid, "dim"),
    }
  elseif tp == "item.started" and type(obj.item) == "table" then
    local it = obj.item
    if it.type == "command_execution" and type(it.command) == "string" then
      local c = clean_shell_cmd(it.command)
      return {
        kind = "tool",
        summary = "执行: " .. c,
        display = paint("💻 执行命令: ", "bcyan") .. c,
      }
    end
  elseif tp == "item.completed" and type(obj.item) == "table" then
    local it = obj.item
    if it.type == "reasoning" and type(it.text) == "string" and util.trim(it.text) ~= "" then
      local t = one_line(it.text, 160)
      return {
        kind = "thinking",
        summary = "思考: " .. one_line(it.text, 70),
        display = paint("💭 思考: " .. t, "dim"),
      }
    elseif it.type == "agent_message" and type(it.text) == "string" and util.trim(it.text) ~= "" then
      if it.phase == "commentary" then
        return {
          kind = "commentary",
          summary = one_line(it.text, 80),
          display = paint("💬 进展: ", "green") .. util.trim(it.text),
        }
      else
        return {
          kind = "result",
          summary = "输出完成",
          display = paint("\n── 输出结果 ──", "bgreen") .. "\n" .. util.trim(it.text),
        }
      end
    elseif it.type == "command_execution" then
      local ec = tonumber(it.exit_code)
      local out_tail = last_nonempty_line(it.aggregated_output, 130)
      if ec ~= nil or out_tail then
        local col = (ec and ec ~= 0) and "red" or "dim"
        local tag = (ec and ec ~= 0) and ("✗ exit=" .. tostring(ec)) or "✓ exit=0"
        return {
          kind = "tool_done",
          summary = nil,
          display = paint("   └─ " .. tag .. (out_tail and (" · " .. out_tail) or ""), col),
        }
      end
    elseif it.type == "file_change" and type(it.changes) == "table" then
      local paths = {}
      for _, ch in ipairs(it.changes) do
        if type(ch) == "table" and ch.path then
          paths[#paths + 1] = short_path(ch.path, cwd)
        end
      end
      if #paths > 0 then
        local joined = table.concat(paths, ", ")
        return {
          kind = "tool",
          summary = "修改 " .. joined,
          display = paint("✏️  修改文件: ", "yellow") .. paint(joined, "bold"),
        }
      end
    end
  end
  return nil
end

local function format_claude(obj, cwd)
  local tp = obj.type
  if tp == "system" and obj.subtype == "init" then
    local dir = short_path(obj.cwd or cwd, nil)
    return {
      kind = "init",
      summary = "Claude 会话已连接",
      display = paint("● Claude 会话已连接", "bcyan") .. paint(" · 目录: " .. dir, "dim"),
    }
  elseif tp == "assistant" and type(obj.message) == "table" and type(obj.message.content) == "table" then
    local displays = {}
    local last_sum = nil
    for _, c in ipairs(obj.message.content) do
      if type(c) == "table" then
        if c.type == "thinking" and type(c.thinking) == "string" and util.trim(c.thinking) ~= "" then
          local t = one_line(c.thinking, 160)
          last_sum = "思考: " .. one_line(c.thinking, 70)
          displays[#displays + 1] = paint("💭 思考: " .. t, "dim")
        elseif c.type == "text" and type(c.text) == "string" and util.trim(c.text) ~= "" then
          last_sum = one_line(c.text, 80)
          displays[#displays + 1] = paint("💬 ", "green") .. util.trim(c.text)
        elseif c.type == "tool_use" then
          local name = tostring(c.name or "tool")
          local inp = type(c.input) == "table" and c.input or {}
          if name == "Read" then
            local p = short_path(inp.file_path or inp.path, cwd)
            last_sum = "读取 " .. p
            displays[#displays + 1] = paint("📖 读取文件: ", "cyan") .. p
          elseif name == "Edit" or name == "MultiEdit" then
            local p = short_path(inp.file_path or inp.path, cwd)
            last_sum = "修改 " .. p
            displays[#displays + 1] = paint("✏️  修改文件: ", "yellow") .. paint(p, "bold")
          elseif name == "Write" then
            local p = short_path(inp.file_path or inp.path, cwd)
            last_sum = "写入 " .. p
            displays[#displays + 1] = paint("📝 写入文件: ", "yellow") .. paint(p, "bold")
          elseif name == "Bash" then
            local cmd = clean_shell_cmd(inp.command or "")
            last_sum = "执行: " .. cmd
            displays[#displays + 1] = paint("💻 执行命令: ", "bcyan") .. cmd
          elseif name == "Grep" or name == "Glob" then
            local pat = one_line(tostring(inp.pattern or ""), 80)
            last_sum = "搜索 " .. pat
            displays[#displays + 1] = paint("🔍 搜索代码: ", "cyan") .. pat
          elseif name == "StructuredOutput" then
            last_sum = "生成结构化结果"
            displays[#displays + 1] = paint("✓ 已输出结构化结果", "green")
          else
            last_sum = "调用 " .. name
            displays[#displays + 1] = paint("🔧 调用工具: ", "cyan") .. name
          end
        end
      end
    end
    if #displays > 0 then
      return {
        kind = "assistant",
        summary = last_sum,
        display = table.concat(displays, "\n"),
      }
    end
  elseif (tp == "result" or obj.duration_api_ms ~= nil) and type(obj.result) == "string" and util.trim(obj.result) ~= "" then
    return {
      kind = "result",
      summary = "执行完成",
      display = paint("\n── 执行完成 ──", "bgreen") .. "\n" .. util.trim(obj.result),
    }
  end
  return nil
end

function M.format_line(line, cwd)
  if type(line) ~= "string" then return nil end
  local trimmed = util.trim(line)
  if trimmed == "" then return nil end

  if trimmed:sub(1, 1) == "{" then
    local ok, obj = pcall(rex.json.decode, trimmed)
    if ok and type(obj) == "table" then
      if obj.event ~= nil then
        return format_agy(obj, cwd)
      elseif obj.type == "thread.started" or obj.type == "turn.started" or obj.type == "turn.completed"
        or obj.type == "item.started" or obj.type == "item.completed" then
        return format_codex(obj, cwd)
      elseif obj.type ~= nil or obj.duration_api_ms ~= nil then
        return format_claude(obj, cwd)
      end
      return nil
    end
  end

  -- Filter out noisy Codex non-interactive approval banner lines
  if trimmed:find("^WARNING: This thread is configured to ask a human")
    or trimmed:find("^%- To review requests yourself")
    or trimmed:find("^%- To change the thread's saved reviewer")
    or trimmed:find("^%- To disable approval prompts") then
    return nil
  end

  return {
    kind = "raw",
    summary = nil,
    display = line,
  }
end

-- Extract the most recent concrete action summary from a live log file tail (for Progress Board!).
function M.latest_action_from_log(log_path, cwd)
  if type(log_path) ~= "string" or log_path == "" or not util.file_exists(log_path) then
    return nil
  end
  local raw = util.tail_text(util.read_file(log_path) or "", 12288)
  if raw == "" then return nil end
  local lines = util.split_lines(raw)
  for i = #lines, 1, -1 do
    local res = M.format_line(lines[i], cwd)
    if res and res.summary and res.summary ~= "" then
      return res.summary
    end
  end
  return nil
end

function M.run_stdin_filter(cwd)
  for line in io.lines() do
    local res = M.format_line(line, cwd)
    if res and res.display and res.display ~= "" then
      io.write(res.display .. "\n")
      io.flush()
    end
  end
end

return M
