-- Pure Lua 5.1 TOML subset parser + config loader/validator for oh-my-aiworkflow v2.
-- Supports: [section], [a.b.c], comments, basic/literal strings, numbers, booleans,
-- single-line and multi-line arrays.

local util = require("util")

local M = {}

local function strip_comment(line)
  local in_dq, in_sq, esc = false, false, false
  for i = 1, #line do
    local c = line:sub(i, i)
    if esc then
      esc = false
    elseif in_dq then
      if c == "\\" then esc = true
      elseif c == '"' then in_dq = false end
    elseif in_sq then
      if c == "'" then in_sq = false end
    else
      if c == '"' then in_dq = true
      elseif c == "'" then in_sq = true
      elseif c == "#" then return line:sub(1, i - 1) end
    end
  end
  return line
end

local function unescape_basic_string(s)
  local out = {}
  local i = 1
  while i <= #s do
    local c = s:sub(i, i)
    if c == "\\" and i < #s then
      local n = s:sub(i + 1, i + 1)
      if n == "n" then out[#out + 1] = "\n"
      elseif n == "r" then out[#out + 1] = "\r"
      elseif n == "t" then out[#out + 1] = "\t"
      elseif n == "\\" then out[#out + 1] = "\\"
      elseif n == '"' then out[#out + 1] = '"'
      else out[#out + 1] = n end
      i = i + 2
    else
      out[#out + 1] = c
      i = i + 1
    end
  end
  return table.concat(out)
end

local function split_array_items(inner)
  local items = {}
  local buf = {}
  local in_dq, in_sq, esc = false, false, false
  for i = 1, #inner do
    local c = inner:sub(i, i)
    if esc then
      buf[#buf + 1] = c
      esc = false
    elseif in_dq then
      buf[#buf + 1] = c
      if c == "\\" then esc = true
      elseif c == '"' then in_dq = false end
    elseif in_sq then
      buf[#buf + 1] = c
      if c == "'" then in_sq = false end
    else
      if c == '"' then
        in_dq = true
        buf[#buf + 1] = c
      elseif c == "'" then
        in_sq = true
        buf[#buf + 1] = c
      elseif c == "," then
        local item = util.trim(table.concat(buf))
        if item ~= "" then items[#items + 1] = item end
        buf = {}
      else
        buf[#buf + 1] = c
      end
    end
  end
  local tail = util.trim(table.concat(buf))
  if tail ~= "" then items[#items + 1] = tail end
  return items
end

local function parse_value(raw, lineno)
  local v = util.trim(raw)
  if v == "true" then return true end
  if v == "false" then return false end
  if v:sub(1, 1) == '"' and v:sub(-1) == '"' and #v >= 2 then
    return unescape_basic_string(v:sub(2, -2))
  end
  if v:sub(1, 1) == "'" and v:sub(-1) == "'" and #v >= 2 then
    return v:sub(2, -2)
  end
  if v:sub(1, 1) == "[" and v:sub(-1) == "]" then
    local inner = v:sub(2, -2)
    local arr = {}
    for _, item in ipairs(split_array_items(inner)) do
      local parsed, err = parse_value(item, lineno)
      if err then return nil, err end
      arr[#arr + 1] = parsed
    end
    return arr
  end
  local num = tonumber((v:gsub("_", "")))
  if num ~= nil then return num end
  return nil, string.format("line %d: unsupported TOML value: %s", lineno or 0, v)
end

local function ensure_table(root, path_str)
  local cur = root
  for seg in path_str:gmatch("[^%.]+") do
    local key = util.trim(seg)
    if key:sub(1, 1) == '"' and key:sub(-1) == '"' then
      key = key:sub(2, -2)
    end
    if type(cur[key]) ~= "table" then
      cur[key] = {}
    end
    cur = cur[key]
  end
  return cur
end

local function array_bracket_balance(s)
  local in_dq, in_sq, esc = false, false, false
  local bal = 0
  for i = 1, #s do
    local c = s:sub(i, i)
    if esc then esc = false
    elseif in_dq then
      if c == "\\" then esc = true
      elseif c == '"' then in_dq = false end
    elseif in_sq then
      if c == "'" then in_sq = false end
    else
      if c == '"' then in_dq = true
      elseif c == "'" then in_sq = true
      elseif c == "[" then bal = bal + 1
      elseif c == "]" then bal = bal - 1 end
    end
  end
  return bal
end

function M.parse_toml(text)
  local root = {}
  local cur = root
  local lines = util.split_lines(text)
  local i = 1
  while i <= #lines do
    local line = util.trim(strip_comment(lines[i]))
    if line ~= "" then
      local section = line:match("^%[(.-)%]$")
      if section and line:sub(1, 2) ~= "[[" then
        cur = ensure_table(root, util.trim(section))
      else
        local key, val_raw = line:match("^([%w_%-%.\"]+)%s*=%s*(.+)$")
        if not key then
          return nil, string.format("line %d: invalid TOML syntax: %s", i, line)
        end
        key = util.trim(key)
        if key:sub(1, 1) == '"' and key:sub(-1) == '"' then
          key = key:sub(2, -2)
        end
        local start_line = i
        local buf = val_raw
        while util.trim(buf):sub(1, 1) == "[" and array_bracket_balance(buf) > 0 do
          i = i + 1
          if i > #lines then
            return nil, string.format("line %d: unterminated array", start_line)
          end
          buf = buf .. " " .. util.trim(strip_comment(lines[i]))
        end
        local parsed, err = parse_value(buf, start_line)
        if err then return nil, err end
        cur[key] = parsed
      end
    end
    i = i + 1
  end
  return root
end

function M.load_toml_file(path)
  local raw, err = util.read_file(path)
  if not raw then return nil, err end
  return M.parse_toml(raw)
end

function M.load_models(repo_root)
  local path = util.join_path(repo_root, "config", "models.toml")
  local cfg, err = M.load_toml_file(path)
  if not cfg then return nil, "failed to load " .. path .. ": " .. tostring(err) end
  local ok, verr = M.validate_models(cfg)
  if not ok then return nil, verr end
  cfg._repo_root = repo_root
  cfg._path = path
  return cfg
end

function M.validate_models(cfg)
  if type(cfg) ~= "table" then return nil, "config must be a table" end
  if type(cfg.settings) ~= "table" then return nil, "missing [settings]" end
  if type(cfg.profiles) ~= "table" then return nil, "missing [profiles]" end
  if type(cfg.roles) ~= "table" then return nil, "missing [roles]" end
  for name, p in pairs(cfg.profiles) do
    if type(p.tool) ~= "string" or p.tool == "" then
      return nil, "profile " .. name .. " missing tool"
    end
    if type(p.model) ~= "string" or p.model == "" then
      return nil, "profile " .. name .. " missing model"
    end
  end
  for rname, r in pairs(cfg.roles) do
    if type(r.profile) ~= "string" or not cfg.profiles[r.profile] then
      return nil, "role " .. rname .. " references unknown profile: " .. tostring(r.profile)
    end
    if r.fallback ~= nil then
      if type(r.fallback) ~= "table" then
        return nil, "role " .. rname .. " fallback must be an array"
      end
      for _, fb in ipairs(r.fallback) do
        if not cfg.profiles[fb] then
          return nil, "role " .. rname .. " fallback references unknown profile: " .. tostring(fb)
        end
      end
    end
  end
  return true
end

function M.load_project_config(cfg, project_name)
  local cache_root = util.expand_home((cfg.settings and cfg.settings.cache_root) or "~/.aiworkflow")
  local proj_dir = util.join_path(cache_root, project_name)
  local path = util.join_path(proj_dir, "project.toml")
  local raw, rerr = util.read_file(path)
  if raw == nil then
    local err_s = tostring(rerr or "")
    local err_low = err_s:lower()
    local is_enoent = err_low:find("no such file or directory", 1, true) ~= nil
      or err_low:find("enoent", 1, true) ~= nil
    if not is_enoent then
      return nil, "failed to read " .. path .. ": " .. err_s, path
    end
    -- Positively verify that project.toml is genuinely absent (and NOT a broken symlink,
    -- unreadable entry, or blocked by an unreadable/broken parent directory).
    local probe_script = table.concat({
      'p="$1"; d="$2"; root="$3"',
      'if [ -L "$p" ]; then echo "BROKEN_SYMLINK"; exit 0; fi',
      'if [ -e "$p" ]; then echo "UNREADABLE"; exit 0; fi',
      'if [ -L "$d" ] && [ ! -d "$d" ]; then echo "DIR_BROKEN_SYMLINK"; exit 0; fi',
      'if [ -e "$d" ]; then',
      '  if [ ! -d "$d" ]; then echo "DIR_NOT_DIR"; exit 0; fi',
      '  if [ ! -r "$d" ] || [ ! -x "$d" ]; then echo "DIR_UNREADABLE"; exit 0; fi',
      '  echo "MISSING"; exit 0',
      'fi',
      'if [ -L "$root" ] && [ ! -d "$root" ]; then echo "ROOT_BROKEN_SYMLINK"; exit 0; fi',
      'if [ -e "$root" ]; then',
      '  if [ ! -d "$root" ]; then echo "ROOT_NOT_DIR"; exit 0; fi',
      '  if [ ! -r "$root" ] || [ ! -x "$root" ]; then echo "ROOT_UNREADABLE"; exit 0; fi',
      'fi',
      'echo "MISSING"',
    }, "\n")
    local pr = rex.exec({ "sh", "-c", probe_script, "wf-cfg-probe", path, proj_dir, cache_root })
    if not pr or not pr.ok then
      return nil, "failed to verify project config path " .. path .. ": " .. tostring((pr and (pr.stderr or pr.stdout)) or err_s), path
    end
    local verdict = util.trim(pr.stdout or "")
    if verdict == "MISSING" then
      return {
        base_branch = nil,
        test_cmd = nil,
        setup_cmd = nil,
        docs_dir = nil,
        copy_in = {},
      }, path
    end
    return nil, string.format("failed to read %s (%s): %s", path, verdict ~= "" and verdict or "UNKNOWN", err_s), path
  end
  local pcfg, err = M.parse_toml(raw)
  if not pcfg then return nil, err, path end
  pcfg.copy_in = pcfg.copy_in or {}
  return pcfg, path
end

return M
