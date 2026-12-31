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

-- Normalize noisy failure text into a stable signature for thrashing detection
function M.error_signature(text)
  if type(text) ~= "string" then return "empty" end
  local lines = M.split_lines(text)
  local kept = {}
  for _, line in ipairs(lines) do
    local t = M.trim(line)
    if t ~= "" then
      local low = t:lower()
      if low:find("error") or low:find("fail") or low:find("assert")
        or low:find("exception") or low:find("conflict") or low:find("traceback")
        or low:find("expected") or low:find("panic") then
        -- Strip volatile numbers/timestamps/hex addresses/tmp suffixes
        local norm = low
        norm = norm:gsub("%d%d%d%d%-%d%d%-%d%d[t ]%d%d:%d%d:%d%d[%w%.:%-]*", "<ts>")
        norm = norm:gsub("0x%x+", "<hex>")
        norm = norm:gsub("%d+%.?%d*m?s", "<dur>")
        norm = norm:gsub("%.tmp%.%d+%.%d+", ".tmp")
        norm = norm:gsub("%s+", " ")
        kept[#kept + 1] = norm:sub(1, 200)
        if #kept >= 8 then break end
      end
    end
  end
  if #kept == 0 then
    local tail = {}
    for i = math.max(1, #lines - 5), #lines do
      local t = M.trim(lines[i])
      if t ~= "" then tail[#tail + 1] = t:lower():gsub("%s+", " "):sub(1, 200) end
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
