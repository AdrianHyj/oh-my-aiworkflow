-- Pure Lua 5.1 utility helpers for oh-my-aiworkflow v2 (Rex 1.0.1 compatible).
-- Avoids io.popen, os.execute, and Lua 5.3/Luau extensions.

local M = {}

local math_random = math.random
local math_floor = math.floor

local seeded = false
local function ensure_seed()
  if not seeded then
    seeded = true
    local ok = pcall(function()
      math.randomseed(os.time() + (os.clock() * 1000000))
    end)
    if not ok then math.randomseed(12345) end
    math_random(); math_random(); math_random()
  end
end

function M.trim(s)
  if type(s) ~= "string" then return "" end
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.starts_with(s, prefix)
  if type(s) ~= "string" or type(prefix) ~= "string" then return false end
  return s:sub(1, #prefix) == prefix
end

function M.ends_with(s, suffix)
  if type(s) ~= "string" or type(suffix) ~= "string" then return false end
  if suffix == "" then return true end
  return s:sub(-#suffix) == suffix
end

function M.split_lines(s)
  local lines = {}
  if type(s) ~= "string" or s == "" then return lines end
  local pos = 1
  while true do
    local i, j = s:find("\r?\n", pos)
    if not i then
      lines[#lines + 1] = s:sub(pos)
      break
    end
    lines[#lines + 1] = s:sub(pos, i - 1)
    pos = j + 1
  end
  return lines
end

function M.deepcopy(v, seen)
  if type(v) ~= "table" then return v end
  seen = seen or {}
  if seen[v] then return seen[v] end
  local out = {}
  seen[v] = out
  for k, val in pairs(v) do
    out[M.deepcopy(k, seen)] = M.deepcopy(val, seen)
  end
  return out
end

function M.contains(arr, target)
  if type(arr) ~= "table" then return false end
  for _, v in ipairs(arr) do
    if v == target then return true end
  end
  return false
end

function M.keys(t)
  local out = {}
  if type(t) ~= "table" then return out end
  for k in pairs(t) do
    out[#out + 1] = k
  end
  table.sort(out, function(a, b) return tostring(a) < tostring(b) end)
  return out
end

function M.expand_home(path)
  if type(path) ~= "string" then return path end
  local home = os.getenv("HOME") or ""
  if path == "~" then return home end
  if path:sub(1, 2) == "~/" then return home .. path:sub(2) end
  return path
end

function M.normalize_path(path)
  if type(path) ~= "string" or path == "" then return "" end
  local p = M.expand_home(path)
  p = p:gsub("\\", "/")
  local leading = p:sub(1, 1) == "/"
  local parts = {}
  for seg in p:gmatch("[^/]+") do
    if seg == "." then
      -- skip
    elseif seg == ".." then
      if #parts > 0 and parts[#parts] ~= ".." then
        parts[#parts] = nil
      elseif not leading then
        parts[#parts + 1] = seg
      end
    else
      parts[#parts + 1] = seg
    end
  end
  local joined = table.concat(parts, "/")
  if leading then return "/" .. joined end
  return joined
end

function M.join_path(...)
  local parts = { ... }
  local clean = {}
  for i = 1, #parts do
    local p = parts[i]
    if type(p) == "string" and p ~= "" then
      if i == 1 then
        clean[#clean + 1] = (p:gsub("/+$", ""))
      else
        p = p:gsub("^/+", ""):gsub("/+$", "")
        if p ~= "" then clean[#clean + 1] = p end
      end
    end
  end
  local res = table.concat(clean, "/")
  if res == "" and parts[1] == "/" then return "/" end
  return res
end

function M.dirname(path)
  local p = M.normalize_path(path)
  if p == "/" then return "/" end
  local d = p:match("^(.*)/[^/]+$")
  if not d or d == "" then
    if p:sub(1, 1) == "/" then return "/" end
    return "."
  end
  return d
end

function M.basename(path)
  local p = M.normalize_path(path)
  return p:match("([^/]+)$") or p
end

function M.shell_quote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local CJK_SEP = {
  ["\227\128\128"] = true, -- U+3000 ideographic space
  ["\227\128\129"] = true, -- 、
  ["\227\128\130"] = true, -- 。
  ["\227\128\138"] = true, -- 《
  ["\227\128\139"] = true, -- 》
  ["\227\128\140"] = true, -- 「
  ["\227\128\141"] = true, -- 」
  ["\227\128\142"] = true, -- 『
  ["\227\128\143"] = true, -- 』
  ["\227\128\144"] = true, -- 【
  ["\227\128\145"] = true, -- 】
  ["\239\188\129"] = true, -- ！
  ["\239\188\136"] = true, -- （
  ["\239\188\137"] = true, -- ）
  ["\239\188\140"] = true, -- ，
  ["\239\188\143"] = true, -- ／
  ["\239\188\154"] = true, -- ：
  ["\239\188\155"] = true, -- ；
  ["\239\188\159"] = true, -- ？
  ["\226\128\147"] = true, -- –
  ["\226\128\148"] = true, -- —
  ["\226\128\152"] = true, -- ‘
  ["\226\128\153"] = true, -- ’
  ["\226\128\156"] = true, -- “
  ["\226\128\157"] = true, -- ”
}

-- Sanitize a work/topic name while preserving Chinese/Unicode UTF-8 characters.
-- Never silently falls back to literal "work"; returns "" if input has no valid characters.
function M.slugify(s)
  local raw = tostring(s or "")
  local tokens = {}
  local i = 1
  local n = #raw
  local max_bytes = 64
  local cur_bytes = 0

  local function push_dash()
    if #tokens > 0 and tokens[#tokens] ~= "-" then
      if cur_bytes + 1 <= max_bytes then
        tokens[#tokens + 1] = "-"
        cur_bytes = cur_bytes + 1
      end
    end
  end

  local function push_tok(tok)
    if cur_bytes + #tok <= max_bytes then
      tokens[#tokens + 1] = tok
      cur_bytes = cur_bytes + #tok
      return true
    end
    return false
  end

  while i <= n do
    local b1 = raw:byte(i)
    if b1 < 128 then
      if b1 >= 65 and b1 <= 90 then
        if not push_tok(string.char(b1 + 32)) then break end
      elseif (b1 >= 97 and b1 <= 122) or (b1 >= 48 and b1 <= 57) or b1 == 95 then
        if not push_tok(string.char(b1)) then break end
      else
        push_dash()
      end
      i = i + 1
    elseif b1 >= 194 and b1 <= 223 and i + 1 <= n then
      local b2 = raw:byte(i + 1)
      if b2 >= 128 and b2 <= 191 then
        if b1 == 194 and b2 <= 160 then
          push_dash()
        else
          if not push_tok(raw:sub(i, i + 1)) then break end
        end
        i = i + 2
      else
        push_dash()
        i = i + 1
      end
    elseif b1 >= 224 and b1 <= 239 and i + 2 <= n then
      local b2, b3 = raw:byte(i + 1, i + 2)
      if b2 >= 128 and b2 <= 191 and b3 >= 128 and b3 <= 191 then
        local seq = raw:sub(i, i + 2)
        if CJK_SEP[seq] then
          push_dash()
        else
          if not push_tok(seq) then break end
        end
        i = i + 3
      else
        push_dash()
        i = i + 1
      end
    elseif b1 >= 240 and b1 <= 244 and i + 3 <= n then
      local b2, b3, b4 = raw:byte(i + 1, i + 3)
      if b2 >= 128 and b2 <= 191 and b3 >= 128 and b3 <= 191 and b4 >= 128 and b4 <= 191 then
        if not push_tok(raw:sub(i, i + 3)) then break end
        i = i + 4
      else
        push_dash()
        i = i + 1
      end
    else
      push_dash()
      i = i + 1
    end
  end

  local out = table.concat(tokens)
  out = out:gsub("^-+", ""):gsub("-+$", "")
  return out
end

function M.file_exists(path)
  if type(path) ~= "string" or path == "" then return false end
  local f = io.open(path, "r")
  if f then
    f:close()
    return true
  end
  return false
end

function M.read_file(path)
  local f, err = io.open(path, "rb")
  if not f then return nil, err end
  local data = f:read("*a")
  f:close()
  return data
end

function M.write_file(path, content)
  local f, err = io.open(path, "wb")
  if not f then return nil, err end
  local ok, werr = f:write(content)
  f:close()
  if not ok then return nil, werr end
  return true
end

function M.mkdir_p(dir)
  if type(dir) ~= "string" or dir == "" then return nil, "empty dir" end
  local r, err = rex.exec({ "mkdir", "-p", dir })
  if not r then return nil, err end
  if not r.ok then return nil, M.trim(r.stderr ~= "" and r.stderr or r.stdout) end
  return true
end

function M.atomic_write(path, content)
  ensure_seed()
  local dir = M.dirname(path)
  local ok, merr = M.mkdir_p(dir)
  if not ok then return nil, merr end
  local tmp = string.format("%s.tmp.%d.%d", path, os.time(), math_random(100000, 999999))
  local wok, werr = M.write_file(tmp, content)
  if not wok then return nil, werr end
  local rok, rerr = os.rename(tmp, path)
  if not rok then
    os.remove(tmp)
    return nil, rerr
  end
  return true
end

function M.read_json(path)
  local raw, err = M.read_file(path)
  if not raw then return nil, err end
  return rex.json.decode(raw)
end

local function collect_json_strings(v, out)
  local tv = type(v)
  if tv == "string" then
    out[#out + 1] = v
  elseif tv == "table" then
    for k, item in pairs(v) do
      if type(k) == "string" then out[#out + 1] = k end
      collect_json_strings(item, out)
    end
  end
end

local function has_substr_in_list(list, needle)
  for _, s in ipairs(list) do
    if s:find(needle, 1, true) then return true end
  end
  return false
end

local function make_unique_sentinel(prefix, existing_strings)
  ensure_seed()
  for _ = 1, 100 do
    local tok = string.format("%s_%d_%d__", prefix, math_random(100000, 999999), math_random(100000, 999999))
    if not has_substr_in_list(existing_strings, tok) then
      return tok
    end
  end
  return prefix .. "_FALLBACK_9918273645__"
end

local function split_dot_path(path)
  local segs = {}
  for seg in tostring(path):gmatch("[^%.]+") do
    segs[#segs + 1] = seg
  end
  return segs
end

local function visit_shape_path(node, segs, idx, on_leaf)
  if type(node) ~= "table" or idx > #segs then return end
  local seg = segs[idx]
  if idx == #segs then
    if seg == "*" then
      for k in pairs(node) do
        on_leaf(node, k)
      end
    else
      on_leaf(node, seg)
    end
    return
  end
  if seg == "*" then
    for _, child in pairs(node) do
      if type(child) == "table" then
        visit_shape_path(child, segs, idx + 1, on_leaf)
      end
    end
  else
    local child = node[seg]
    if type(child) == "table" then
      visit_shape_path(child, segs, idx + 1, on_leaf)
    end
  end
end

-- Encode JSON while preserving empty array (`[]`) and explicit `null` shapes in Lua 5.1.
-- `shape` is optional: { arrays = { "findings", "tasks.*.depends_on" }, nullable = { "spec_change_reason" } }.
function M.encode_json(val, indent, shape)
  if type(val) ~= "table" or type(shape) ~= "table" then
    return rex.json.encode(val, { indent = indent ~= false })
  end

  local copy = M.deepcopy(val)
  local existing_strings = {}
  collect_json_strings(copy, existing_strings)

  local arr_tok = nil
  local null_tok = nil

  if type(shape.arrays) == "table" and #shape.arrays > 0 then
    arr_tok = make_unique_sentinel("__WF_JSON_EMPTY_ARR", existing_strings)
    existing_strings[#existing_strings + 1] = arr_tok
    for _, path in ipairs(shape.arrays) do
      local segs = split_dot_path(path)
      if #segs > 0 then
        visit_shape_path(copy, segs, 1, function(tbl, key)
          local v = tbl[key]
          if type(v) == "table" and next(v) == nil then
            tbl[key] = arr_tok
          end
        end)
      end
    end
  end

  if type(shape.nullable) == "table" and #shape.nullable > 0 then
    null_tok = make_unique_sentinel("__WF_JSON_NULL", existing_strings)
    for _, path in ipairs(shape.nullable) do
      local segs = split_dot_path(path)
      if #segs > 0 then
        visit_shape_path(copy, segs, 1, function(tbl, key)
          if tbl[key] == nil then
            tbl[key] = null_tok
          end
        end)
      end
    end
  end

  local encoded, err = rex.json.encode(copy, { indent = indent ~= false })
  if not encoded then return nil, err end
  if arr_tok then
    encoded = (encoded:gsub('"' .. arr_tok .. '"', "[]"))
  end
  if null_tok then
    encoded = (encoded:gsub('"' .. null_tok .. '"', "null"))
  end
  return encoded
end

function M.write_json(path, val, indent, shape)
  local encoded, err = M.encode_json(val, indent, shape)
  if not encoded then return nil, err end
  return M.atomic_write(path, encoded .. "\n")
end

function M.now_iso()
  return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

function M.uuid()
  local r = rex.exec({ "uuidgen" })
  if r and r.ok then
    local u = M.trim(r.stdout):lower()
    if u:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") then
      return u
    end
  end
  ensure_seed()
  local template = "xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx"
  return (template:gsub("[xy]", function(c)
    local v = (c == "x") and math_random(0, 15) or math_random(8, 11)
    return string.format("%x", v)
  end))
end

-- Pure Lua 5.1 32-bit FNV-1a hash (no bit library required)
function M.fnv1a32(s)
  local h = 2166136261
  local MOD = 4294967296
  local PRIME = 16777619
  for i = 1, #s do
    local b = s:byte(i)
    -- XOR byte-wise using arithmetic so it works cleanly in plain Lua 5.1
    local lo = h % 256
    local x = 0
    local bitv = 1
    for _ = 1, 8 do
      local hb = lo % 2
      local bb = b % 2
      if hb ~= bb then x = x + bitv end
      lo = math_floor(lo / 2)
      b = math_floor(b / 2)
      bitv = bitv * 2
    end
    h = (h - (h % 256)) + x
    -- Multiply modulo 2^32 using split halves to avoid float precision loss (2^53)
    local h_hi = math_floor(h / 65536)
    local h_lo = h % 65536
    local p_hi = math_floor(PRIME / 65536)
    local p_lo = PRIME % 65536
    local mid = (h_hi * p_lo + h_lo * p_hi) % 65536
    h = (h_lo * p_lo + mid * 65536) % MOD
  end
  return string.format("%08x", h)
end

function M.strip_trailing_whitespace(text)
  if type(text) ~= "string" then return "" end
  local lines = M.split_lines(text)
  for i = 1, #lines do
    lines[i] = (lines[i]:gsub("[ \t\r]+$", ""))
  end
  local had_trailing_nl = (#lines > 1 and lines[#lines] == "")
  while #lines > 1 and lines[#lines] == "" do
    lines[#lines] = nil
  end
  local out = table.concat(lines, "\n")
  if out ~= "" and had_trailing_nl then
    out = out .. "\n"
  end
  return out
end

local function strip_ansi(s)
  if type(s) ~= "string" then return "" end
  return (s:gsub("\27%[[0-9;?]*[ -/]*[@-~]", ""))
end

local SOURCE_FILE_EXTS = {
  lua = true, py = true, pyi = true, pyx = true, rb = true, php = true, pl = true, pm = true,
  sh = true, bash = true, zsh = true, ksh = true, fish = true, ps1 = true,
  js = true, mjs = true, cjs = true, jsx = true, ts = true, mts = true, cts = true, tsx = true,
  vue = true, svelte = true,
  c = true, h = true, cc = true, cpp = true, cxx = true, hh = true, hpp = true, hxx = true,
  go = true, rs = true, zig = true, nim = true, swift = true, m = true, mm = true,
  java = true, kt = true, kts = true, scala = true, groovy = true, cs = true, fs = true,
  dart = true, ex = true, exs = true, erl = true, hrl = true, hs = true, ml = true, mli = true,
  clj = true, cljs = true, r = true, jl = true, sql = true,
  json = true, toml = true, yaml = true, yml = true, xml = true, html = true, css = true, scss = true,
  md = true, rst = true, proto = true, graphql = true, tf = true,
}

local function normalize_source_loc(pre, tok)
  if tok:find("://", 1, true) or tok:sub(1, 2) == "//" then
    return nil
  end
  local base = tok:match("([^/\\]+)$") or tok
  local ext = base:match("%.([a-z][a-z0-9]*)$")
  if ext and SOURCE_FILE_EXTS[ext] then
    return pre .. tok .. ":<line>"
  end
  return nil
end

local function normalize_error_line(raw_line)
  local norm = M.trim(strip_ansi(raw_line)):lower()
  if norm == "" then return "" end
  -- Strip volatile timestamps, hex addresses, tmp suffixes, progress %, durations, and pass/total counts
  norm = norm:gsub("%d%d%d%d%-%d%d%-%d%d[t ]%d%d:%d%d:%d%d[%w%.:%-]*", "<ts>")
  norm = norm:gsub("0x%x+", "<hex>")
  norm = norm:gsub("%.tmp%.%d+%.%d+", ".tmp")
  -- Progress percentages like [ 42%], (100%), 42.5%
  norm = norm:gsub("%[%s*%d+%.?%d*%%%s*%]", "")
  norm = norm:gsub("%(%s*%d+%.?%d*%%%s*%)", "")
  norm = norm:gsub("%f[%d]%d+%.?%d*%%", "<pct>")
  -- Pad with spaces for boundary-safe duration, traceback line-number & aggregate count replacements
  local padded = " " .. norm .. " "
  padded = padded:gsub("([%s%(%[=,;:])%d+:%d%d:%d%d([%s%)%],;:%.])", "%1<dur>%2")
  padded = padded:gsub("([%s%(%[=,;:])%d+m%s*%d+%.?%d*s([%s%)%],;:%.])", "%1<dur>%2")
  padded = padded:gsub("([%s%(%[=,;:])%d+%.?%d*%s*ms([%s%)%],;:%.])", "%1<dur>%2")
  padded = padded:gsub("([%s%(%[=,;:])%d+%.?%d*%s*us([%s%)%],;:%.])", "%1<dur>%2")
  padded = padded:gsub("([%s%(%[=,;:])%d+%.?%d*%s*ns([%s%)%],;:%.])", "%1<dur>%2")
  padded = padded:gsub("([%s%(%[=,;:])%d+%.?%d*%s*sec[onds]*([%s%)%],;:%.])", "%1<dur>%2")
  padded = padded:gsub("([%s%(%[=,;:])%d+%.?%d*%s*s([%s%)%],;:%.])", "%1<dur>%2")
  padded = padded:gsub("<dur>%s*%(<dur>%)", "<dur>")
  -- Strip volatile traceback file:line(:col) for recognizable source files (never host:port or URLs) and "line N" numbers
  padded = padded:gsub("([%s%(%[=,;:'\"])([^%s%(%[=,;:'\"]+):%d+:%d+%f[%s%)%],;:'\"%.]", normalize_source_loc)
  padded = padded:gsub("([%s%(%[=,;:'\"])([^%s%(%[=,;:'\"]+):%d+%f[%s%)%],;:'\"%.]", normalize_source_loc)
  padded = padded:gsub("([%s%(%[=,;:]line%s+)%d+%f[%s%)%],;:]", "%1<line>")
  -- Aggregate pass/total/skip/warn/collected/ran counts
  padded = padded:gsub("([%s%(%[=,;:])%d+%s+passed([%s%)%],;:%.])", "%1<n> passed%2")
  padded = padded:gsub("([%s%(%[=,;:])%d+%s+passing([%s%)%],;:%.])", "%1<n> passing%2")
  padded = padded:gsub("([%s%(%[=,;:])%d+%s+total([%s%)%],;:%.])", "%1<n> total%2")
  padded = padded:gsub("([%s%(%[=,;:])passed%s*[:=]%s*%d+([%s%)%],;:%.])", "%1passed=<n>%2")
  padded = padded:gsub("([%s%(%[=,;:])total%s*[:=]%s*%d+([%s%)%],;:%.])", "%1total=<n>%2")
  padded = padded:gsub("([%s%(%[=,;:])%d+%s+skipped([%s%)%],;:%.])", "%1<n> skipped%2")
  padded = padded:gsub("([%s%(%[=,;:])%d+%s+ignored([%s%)%],;:%.])", "%1<n> ignored%2")
  padded = padded:gsub("([%s%(%[=,;:])%d+%s+warnings?([%s%)%],;:%.])", "%1<n> warning%2")
  padded = padded:gsub("([%s%(%[=,;:])%d+%s+deselected([%s%)%],;:%.])", "%1<n> deselected%2")
  padded = padded:gsub("([%s%(%[=,;:])%d+%s+xfailed([%s%)%],;:%.])", "%1<n> xfailed%2")
  padded = padded:gsub("([%s%(%[=,;:])%d+%s+xpassed([%s%)%],;:%.])", "%1<n> xpassed%2")
  padded = padded:gsub("([%s%(%[=,;:])%d+%s+filtered%s+out([%s%)%],;:%.])", "%1<n> filtered out%2")
  padded = padded:gsub("([%s%(%[=,;:])%d+%s+measured([%s%)%],;:%.])", "%1<n> measured%2")
  padded = padded:gsub("([%s%(%[=,;:])ran%s+%d+%s+tests?([%s%)%],;:%.])", "%1ran <n> tests%2")
  padded = padded:gsub("([%s%(%[=,;:])collected%s+%d+%s+items?([%s%)%],;:%.])", "%1collected <n> items%2")
  padded = padded:gsub("([%s%(%[=,;:])%d+/%d+%s+passed([%s%)%],;:%.])", "%1<n>/<n> passed%2")
  padded = padded:gsub("([%s%(%[=,;:])%d+%s+of%s+%d+([%s%)%],;:%.])", "%1<n> of <n>%2")
  norm = M.trim(padded:gsub("%s+", " "))
  return norm:sub(1, 200)
end

local function normalize_summary_line(core)
  local norm = normalize_error_line(core)
  if norm == "" then return "" end
  local s = " " .. norm .. " "
  -- Strip optional non-failure statistical clauses (passed/passing/skipped/ignored/warnings/
  -- deselected/xfailed/xpassed/filtered out/measured/total/ran/collected/pending/todo/ok/succeeded)
  -- together with adjacent commas/semicolons so 0-passed vs non-zero-passed summaries hash identically.
  local drop_patterns = {
    "<n>/<n>%s+passed",
    "<n>%s+of%s+<n>",
    "<n>%s+passed",
    "<n>%s+passing",
    "<n>%s+skipped",
    "<n>%s+ignored",
    "<n>%s+warnings?",
    "<n>%s+deselected",
    "<n>%s+xfailed",
    "<n>%s+xpassed",
    "<n>%s+filtered%s+out",
    "<n>%s+measured",
    "<n>%s+total",
    "passed=<n>",
    "total=<n>",
    "ran%s+<n>%s+tests?",
    "collected%s+<n>%s+items?",
    "%d+%s+pending",
    "%d+%s+todo",
    "%d+%s+ok",
    "%d+%s+succeeded",
    "skipped%s*[:=]%s*%d+",
    "ignored%s*[:=]%s*%d+",
    "warnings?%s*[:=]%s*%d+",
    "pending%s*[:=]%s*%d+",
  }
  for _, pat in ipairs(drop_patterns) do
    s = s:gsub("[,;]%s*" .. pat .. "%f[%s%),;%.]", "")
    s = s:gsub("([%s%(%.:])" .. pat .. "%s*[,;]", "%1")
    s = s:gsub("([%s%(%.:])" .. pat .. "%f[%s%),;%.]", "%1")
  end
  s = s:gsub("([%.:])%s*[,;]+", "%1 ")
  s = s:gsub("[,;]%s*[,;]+", ",")
  s = s:gsub("[,;]%s+(finished%s+in%s+<dur>)", " %1")
  s = s:gsub("[,;]%s+(in%s+<dur>)", " %1")
  s = s:gsub("^%s*[,;]+%s*", "")
  s = s:gsub("%s*[,;]+%s*$", "")
  s = M.trim(s:gsub("%s+", " "))
  if s == "" or s == "<dur>" or s == "(<dur>)" or s == "in <dur>" or s == "finished in <dur>" then
    return ""
  end
  return s
end

local function is_banner_line(low)
  if low:match("^[=%-%*_%s]+$") then return true end
  -- Decorative banner like "=== FAILURES ===" or "=== short test summary info ===" (no digits/paths/colons)
  if low:match("^[=%-%*_]+%s*[a-z%s]+%s*[=%-%*_]+$") then
    return true
  end
  return false
end

local function extract_go_fail_pkg(t)
  -- Go package failure summary lines:
  --   FAIL	example.com/app/pkg/auth	0.015s
  --   FAIL	example.com/app/pkg/auth	0.015s	coverage: 45.2% of statements
  --   FAIL	example.com/app/pkg/auth	1m2.3s
  --   FAIL	example.com/app/pkg/auth	(cached)
  local pkg, rest = t:match("^FAIL%s+(%S+)%s+(.+)$")
  if not pkg or not rest then return nil end
  local rlow = M.trim(rest):lower()
  if rlow:match("^%d+%.?%d*[mun]?s$")
    or rlow:match("^%d+%.?%d*[mun]?s%s+coverage:")
    or rlow:match("^%d+m%s*%d+%.?%d*s$")
    or rlow:match("^%d+m%s*%d+%.?%d*s%s+coverage:")
    or rlow == "(cached)" then
    return pkg
  end
  return nil
end

local function is_summary_line(low)
  local core = M.trim(low:gsub("^[=%-%*_]+", ""):gsub("[=%-%*_]+$", ""))
  if core == "" then return false end
  if core:match("^summary:") then return true end
  if core:match("^test result:") then return true end
  if core:match("^tests?:%s*%d+") or core:match("^test suites?:%s*%d+") then return true end
  if core:match("^ran%s+%d+%s+tests?") or core:match("^collected%s+%d+%s+items?") then return true end
  -- Go package summary lines (`FAIL\t<pkg>\t0.123s`, `FAIL\t<pkg>\t(cached)`, standalone `FAIL`)
  if core:match("^fail%s+%S+%s+%d+%.?%d*[mun]?s$")
    or core:match("^fail%s+%S+%s+%d+%.?%d*[mun]?s%s+coverage:")
    or core:match("^fail%s+%S+%s+%d+m%s*%d+%.?%d*s$")
    or core:match("^fail%s+%S+%s+%(cached%)$")
    or core == "fail" then
    return true
  end
  if core:match("^%d+%s+failed%f[%W]")
    or core:match("^%d+%s+failing%f[%W]")
    or core:match("^%d+%s+passed%f[%W]")
    or core:match("^%d+%s+passing%f[%W]")
    or core:match("^%d+%s+errors?%f[%W]")
    or core:match("^%d+%s+%a+.-,%s*%d+%s+passed%f[%W]")
    or core:match("^%d+%s+%a+.-;%s*%d+%s+passed%f[%W]")
    or core:match("^%d+%s+%a+.-,%s*%d+%s+failed%f[%W]") then
    return true
  end
  return false
end

local PYTEST_PASS_STATUS = {
  passed = true,
  skipped = true,
  xfail = true,
  xfailed = true,
  xpass = true,
  xpassed = true,
}

local PYTEST_FAIL_STATUS = {
  failed = true,
  error = true,
}

local function is_pytest_nodeid(id)
  if type(id) ~= "string" or id == "" then return false end
  local left, right = id:match("^(.-)::(.+)$")
  if left and right and left ~= "" and right ~= "" then
    -- Pytest nodeids always have a file/module path (containing `.`, `/`, or `\`) before `::`
    if left:find(".", 1, true) or left:find("/", 1, true) or left:find("\\", 1, true) then
      return true
    end
    return false
  end
  -- File-level pytest summary entry like `FAILED tests/test_mod.py`
  if id:match("^%S+%.py$") then
    return true
  end
  return false
end

local function split_pytest_summary_reason(body)
  local depth = 0
  local i = 1
  local n = #body
  while i <= n do
    local ch = body:sub(i, i)
    if ch == "[" then
      depth = depth + 1
    elseif ch == "]" and depth > 0 then
      depth = depth - 1
    elseif depth == 0 and body:sub(i, i + 2) == " - " then
      return M.trim(body:sub(1, i - 1)), M.trim(body:sub(i + 3))
    end
    i = i + 1
  end
  return M.trim(body), nil
end

-- Parse pytest verbose nodeid lines (allowing spaces/brackets/colons inside parameterized IDs):
--   tests/test_error.py::test_input[bad value] PASSED [ 42%]
--   tests/test_error.py::test_delay[1s] FAILED [ 10%]
--   tests/test_error.py::test_skip[has space] SKIPPED (reason) [ 42%]
-- Returns kind ("pass"|"fail"), canonical_id (verbatim), status_lower; or nil.
local function parse_pytest_verbose_line(t)
  if not t:find("::", 1, true) then return nil end
  -- Strip optional trailing pytest progress percentage `[ 42%]`
  local body = t:gsub("%s*%[%s*%d+%.?%d*%%%s*%]$", "")
  local node_id, status = body:match("^(.-)%s+(%u+)$")
  if node_id and status then
    local sl = status:lower()
    local trimmed_id = M.trim(node_id)
    if (PYTEST_PASS_STATUS[sl] or PYTEST_FAIL_STATUS[sl]) and is_pytest_nodeid(trimmed_id) then
      return PYTEST_PASS_STATUS[sl] and "pass" or "fail", trimmed_id, sl
    end
  end
  local node_id2, status2 = body:match("^(.-)%s+(%u+)%s*%b()$")
  if node_id2 and status2 then
    local sl2 = status2:lower()
    local trimmed_id2 = M.trim(node_id2)
    if PYTEST_PASS_STATUS[sl2] and is_pytest_nodeid(trimmed_id2) then
      return "pass", trimmed_id2, sl2
    end
  end
  return nil
end

-- Classify a trimmed ANSI-free test output line into:
--   "pass"                         -> non-failing test output (ignored)
--   "fail", canonical_id, detail   -> failing test case with verbatim canonical ID + optional detail
--   nil                            -> regular line
local function classify_test_case_line(t, low)
  -- 1. Pytest short-summary failure lines (exact uppercase prefix + valid pytest nodeid)
  local py_failed_rest = t:match("^FAILED%s+(.+)$")
  if py_failed_rest then
    local id, detail = split_pytest_summary_reason(py_failed_rest)
    if is_pytest_nodeid(id) then
      return "fail", "pytest-failed:" .. id, detail
    end
  end
  local py_err_col = t:match("^ERROR%s+collecting%s+(.+)$")
  if py_err_col then
    return "fail", "pytest-error:collecting:" .. M.trim(py_err_col), nil
  end
  local py_err_rest = t:match("^ERROR%s+(.+)$")
  if py_err_rest then
    local id, detail = split_pytest_summary_reason(py_err_rest)
    if is_pytest_nodeid(id) then
      return "fail", "pytest-error:" .. id, detail
    end
  end

  -- 2. Pytest short-summary passing/skipped/xfail lines (exact uppercase prefix)
  if t:match("^PASSED%s+")
    or t:match("^SKIPPED%s+")
    or t:match("^XFAIL%s+")
    or t:match("^XFAILED%s+")
    or t:match("^XPASS%s+")
    or t:match("^XPASSED%s+") then
    return "pass"
  end

  -- 3. Pytest verbose nodeid lines (handles spaces inside `[param]` IDs)
  local pv_kind, pv_id, pv_status = parse_pytest_verbose_line(t)
  if pv_kind == "pass" then
    return "pass"
  elseif pv_kind == "fail" then
    return "fail", "pytest-" .. pv_status .. ":" .. pv_id, nil
  end

  -- 4. Pytest compact dot-progress lines like `tests/test_foo.py ..F. [ 40%]`
  if low:match("^%S+%s+[%.sxfep]+%s*%[%s*%d+%.?%d*%%%s*%]$") then
    return "pass"
  end

  -- 5. Repo PASS / FAIL format (`PASS  <name>` / `FAIL  <name> -> <detail>`)
  if t:match("^PASS  +") or t == "PASS" then
    return "pass"
  end
  local repo_left, repo_right = t:match("^FAIL  +(.-)%s+%->%s+(.+)$")
  if repo_left and M.trim(repo_left) ~= "" then
    return "fail", "fail:" .. M.trim(repo_left), M.trim(repo_right)
  end

  -- 6. Go test format (`--- PASS:`, `--- FAIL: TestName (0.01s)`, `ok <pkg> <dur>`, `? <pkg> [no test files]`)
  if t:match("^%-%-%-%s+PASS:")
    or low:match("^ok%s+%S+%s+%d+%.?%d*[mun]?s%f[%W]")
    or low:match("^ok%s+%S+%s+%d+m%s*%d+%.?%d*s%f[%W]")
    or low:match("^ok%s+%S+%s+%(cached%)")
    or low:match("^%?%s+%S+%s+%[no test files%]") then
    return "pass"
  end
  local go_fail = t:match("^%-%-%-%s+FAIL:%s*(.+)$")
  if go_fail then
    local go_id = M.trim((go_fail:gsub("%s*%(%d+m%s*%d+%.?%d*s%)%s*$", ""):gsub("%s*%(%d+%.?%d*[mun]?s%)%s*$", "")))
    if go_id ~= "" then
      return "fail", "go-fail:" .. go_id, nil
    end
  end

  -- 7. TAP format (`ok 1 ...` / `not ok 1 - ...`)
  if low:match("^ok%s+%d+") then
    return "pass"
  end
  local tap_rest = t:match("^[Nn][Oo][Tt]%s+[Oo][Kk]%s+%d+%s*%-?%s*(.+)$")
  if tap_rest and M.trim(tap_rest) ~= "" then
    return "fail", "tap-fail:" .. M.trim(tap_rest), nil
  end

  -- 8. Rust/Cargo format (`test foo ... ok` / `test foo ... ignored` / `test foo ... FAILED`)
  if low:match("^test%s+.+%s+%.%.%.%s+ok%f[%W]") or low:match("^test%s+.+%s+%.%.%.%s+ignored%f[%W]") then
    return "pass"
  end
  local cargo_fail = t:match("^test%s+(.+)%s+%.%.%.%s+FAILED%f[%W]")
  if cargo_fail then
    return "fail", "cargo-fail:" .. M.trim(cargo_fail), nil
  end

  return nil
end

-- Normalize noisy failure text into a stable signature for thrashing detection.
-- Immune to pass/total counts, durations, progress percentages, timestamps, hex addresses,
-- traceback line shifts, and failure output ordering; preserves full case-sensitive parameterized failing test IDs.
function M.error_signature(text)
  if type(text) ~= "string" then return "empty" end
  local lines = M.split_lines(text)
  local test_case_ids = {}
  local pending_go_fails = {}
  local detail_lines = {}
  local summary_lines = {}
  local seen_ids = {}
  local seen_details = {}
  local seen_summaries = {}

  local function add_test_case_id(id)
    if id and id ~= "" and not seen_ids[id] then
      seen_ids[id] = true
      test_case_ids[#test_case_ids + 1] = id
    end
  end

  local function flush_pending_go_fails(pkg)
    if #pending_go_fails == 0 then return end
    for _, go_name in ipairs(pending_go_fails) do
      if pkg and pkg ~= "" then
        add_test_case_id("go-fail:" .. pkg .. "::" .. go_name)
      else
        add_test_case_id("go-fail:" .. go_name)
      end
    end
    pending_go_fails = {}
  end

  local function add_detail(raw_detail)
    local norm = normalize_error_line(raw_detail)
    if norm ~= "" and not seen_details[norm] then
      seen_details[norm] = true
      detail_lines[#detail_lines + 1] = norm
    end
  end

  for _, line in ipairs(lines) do
    local t = M.trim(strip_ansi(line))
    if t ~= "" then
      local low = t:lower()
      if not is_banner_line(low) then
        -- Classify explicit test-case pass/fail lines BEFORE aggregate summary lines so
        -- failure details containing summary-like text (e.g. `1 failed, 2 passed`) are never dropped.
        local tc_kind, tc_id, tc_detail = classify_test_case_line(t, low)
        if tc_kind == "fail" and tc_id and tc_id ~= "" then
          if M.starts_with(tc_id, "go-fail:") then
            pending_go_fails[#pending_go_fails + 1] = tc_id:sub(9)
          else
            add_test_case_id(tc_id)
          end
          if tc_detail and tc_detail ~= "" then
            add_detail(tc_detail)
          end
        elseif tc_kind == "pass" then
          -- A Go package-level pass/no-test boundary ends any orphaned pending Go failures
          if #pending_go_fails > 0 and (low:match("^ok%s+%S+") or low:match("^%?%s+%S+%s+%[no test files%]")) then
            flush_pending_go_fails(nil)
          end
        elseif is_summary_line(low) then
          local go_pkg = extract_go_fail_pkg(t)
          if go_pkg and #pending_go_fails > 0 then
            flush_pending_go_fails(go_pkg)
          end
          local core = M.trim(low:gsub("^[=%-%*_]+", ""):gsub("[=%-%*_]+$", ""))
          local norm = normalize_summary_line(core)
          if norm ~= "" and not seen_summaries[norm] then
            seen_summaries[norm] = true
            summary_lines[#summary_lines + 1] = norm
          end
        elseif low:find("error") or low:find("fail") or low:find("assert")
          or low:find("exception") or low:find("conflict") or low:find("traceback")
          or low:find("expected") or low:find("panic") or low:find("did not raise") then
          add_detail(t)
        end
      end
    end
  end

  flush_pending_go_fails(nil)

  table.sort(test_case_ids)
  table.sort(detail_lines)
  table.sort(summary_lines)

  -- When canonical failing test case IDs are identified, hash ONLY the deduplicated sorted IDs
  -- so volatile traceback line-number shifts or surrounding failure noise cannot defeat thrashing detection.
  local kept = {}
  if #test_case_ids > 0 then
    for _, id in ipairs(test_case_ids) do
      kept[#kept + 1] = "ID:" .. id
    end
  elseif #detail_lines > 0 then
    for _, l in ipairs(detail_lines) do
      kept[#kept + 1] = "DETAIL:" .. l
    end
  elseif #summary_lines > 0 then
    kept = summary_lines
  else
    local tail = {}
    for i = math.max(1, #lines - 5), #lines do
      local norm = normalize_error_line(lines[i])
      if norm ~= "" then tail[#tail + 1] = norm end
    end
    kept = tail
  end
  if #kept == 0 then return "empty" end
  return M.fnv1a32(table.concat(kept, "\n"))
end

function M.is_pid_alive(pid)
  local n = tonumber(pid)
  if not n or n <= 0 then return false end
  local r = rex.exec({ "kill", "-0", tostring(math_floor(n)) })
  return r ~= nil and r.ok == true
end

function M.list_dir(dir)
  local r = rex.exec({ "ls", "-1A", dir })
  if not r or not r.ok then return {} end
  local out = {}
  for _, line in ipairs(M.split_lines(r.stdout)) do
    local t = M.trim(line)
    if t ~= "" then out[#out + 1] = t end
  end
  return out
end

function M.tail_text(text, max_chars)
  max_chars = max_chars or 8000
  if type(text) ~= "string" then return "" end
  if #text <= max_chars then return text end
  return "...(truncated)...\n" .. text:sub(#text - max_chars + 1)
end

-- Extract JSON object/array from raw model output (handles markdown fences)
function M.extract_json(raw)
  if type(raw) ~= "string" then return nil, "not a string" end
  local trimmed = M.trim(raw)
  local val, err = rex.json.decode(trimmed)
  if val ~= nil then return val end
  -- Try fenced ```json ... ```
  local fenced = trimmed:match("```json%s*(.-)%s*```") or trimmed:match("```%s*(.-)%s*```")
  if fenced then
    val = rex.json.decode(M.trim(fenced))
    if val ~= nil then return val end
  end
  -- Fallback: outermost { ... } or [ ... ]
  local s_obj = trimmed:find("{")
  local e_obj = trimmed:match(".*()}")
  if s_obj and e_obj and e_obj >= s_obj then
    val = rex.json.decode(trimmed:sub(s_obj, e_obj))
    if val ~= nil then return val end
  end
  return nil, err or "could not extract JSON"
end

return M
