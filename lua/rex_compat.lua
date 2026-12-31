-- Rex 1.0.1 compatibility layer.
-- Verified against live rex 1.0.1 (API revision 31):
--   - rex.block("label") handle syntax is NOT available -> use list_blocks + rex.block.call
--   - com.superlogical.terminal.input is NOT available -> use block.event (paste + key) or write
--   - com.superlogical.terminal.format has NO `area` param -> use trim + max_bytes
--   - rex.exec.session / rex.profile are NOT available

local M = {}

local TERMINAL_CREATOR = "com.superlogical.terminal"
local SHELL_FLAVOR = "com.superlogical.terminal.shell"

M.TERMINAL_CREATOR = TERMINAL_CREATOR
M.SHELL_FLAVOR = SHELL_FLAVOR

local attached_sessions = {}

function M.ensure_attached(session_id)
  if not session_id or session_id == "" then return true end
  if attached_sessions[session_id] then return true end
  if rex.session_id == session_id then
    attached_sessions[session_id] = true
    return true
  end
  if rex.session and rex.session.attach then
    local ok, res = pcall(function()
      return rex.session.attach{ session_id = session_id }
    end)
    if ok and res then
      attached_sessions[session_id] = true
      return true
    end
    -- Fallback via rex.call("session.attach")
    local ares, aerr = rex.call("session.attach", { session_id = session_id })
    if ares then
      attached_sessions[session_id] = true
      return true
    end
    return nil, aerr
  end
  return true
end

local function flatten_blocks(node, out)
  if type(node) ~= "table" then return end
  if node.block_id then
    out[#out + 1] = node
  end
  if node.blocks then
    for _, b in ipairs(node.blocks) do flatten_blocks(b, out) end
  end
  if node.children then
    for _, c in ipairs(node.children) do flatten_blocks(c, out) end
  end
  if node.first then flatten_blocks(node.first, out) end
  if node.second then flatten_blocks(node.second, out) end
  if node.root then flatten_blocks(node.root, out) end
end

function M.list_blocks(session_id)
  local sid = session_id or rex.session_id
  M.ensure_attached(sid)
  local res, err = rex.session.list_blocks{ session_id = sid }
  if not res then return nil, err end
  return res.blocks or {}
end

function M.view(session_id)
  local sid = session_id or rex.session_id
  M.ensure_attached(sid)
  return rex.session.view{ session_id = sid }
end

function M.resolve_block(target, session_id)
  if not target or target == "" then return nil, "empty block target" end
  if target:sub(1, 6) == "block:" then return target end
  local blocks, err = M.list_blocks(session_id)
  if not blocks then return nil, err end
  local matches = {}
  for _, b in ipairs(blocks) do
    if b.label == target or b.block_id == target then
      matches[#matches + 1] = b.block_id
    elseif b.block_id and #target >= 4 and b.block_id:sub(-#target) == target then
      matches[#matches + 1] = b.block_id
    end
  end
  if #matches == 1 then return matches[1] end
  if #matches > 1 then return nil, "ambiguous block target: " .. target end
  return nil, "block not found: " .. target
end

function M.block_exists(block_id, session_id)
  if not block_id or block_id == "" then return false end
  local blocks = M.list_blocks(session_id)
  if not blocks then return false end
  for _, b in ipairs(blocks) do
    if b.block_id == block_id then return true end
  end
  return false
end

function M.term_call(block_id, method, args, session_id)
  args = args or {}
  args.block_id = block_id
  if session_id and session_id ~= "" then
    M.ensure_attached(session_id)
    args.session_id = session_id
  end
  return rex.block.call(TERMINAL_CREATOR, method, args)
end

function M.capture(block_id, opts, session_id)
  opts = opts or {}
  local res, err = M.term_call(block_id, "format", {
    format = opts.format or "text",
    trim = opts.trim ~= false,
    unwrap = opts.unwrap == true,
    max_bytes = opts.max_bytes or 65536,
  }, session_id)
  if not res then return nil, err end
  return res.content or "", res
end

function M.process(block_id, session_id)
  return M.term_call(block_id, "process", {}, session_id)
end

function M.program_status(block_id, session_id)
  local res, err = M.term_call(block_id, "program_status", {}, session_id)
  if not res then return nil, err end
  return res.records or {}
end

function M.write(block_id, data, session_id)
  return M.term_call(block_id, "write", { data = data }, session_id)
end

-- Safe replacement for missing com.superlogical.terminal.input in Rex 1.0.1
function M.send_line(session_id, block_id, text)
  local sid = session_id or rex.session_id
  local ok, err = rex.call("block.event", {
    session_id = sid,
    block_id = block_id,
    event = { type = "paste", payload = { text = text } },
  })
  if not ok then
    local wok, werr = M.write(block_id, text .. "\r")
    if not wok then return nil, err or werr end
    return true
  end
  local kok, kerr = rex.call("block.event", {
    session_id = sid,
    block_id = block_id,
    event = { type = "key", payload = { key = "enter" } },
  })
  if not kok then
    M.write(block_id, "\r")
    return true, kerr
  end
  return true
end

function M.make_terminal_layout(opts)
  local options = {}
  if opts.command then options.command = opts.command end
  if opts.cwd then options.cwd = opts.cwd end
  if opts.env then options.env = opts.env end
  if opts.shell then options.shell = opts.shell end
  if opts.initial_input then options.initial_input = opts.initial_input end
  if opts.keep_open ~= false then
    options.exit = { on_completion = false }
  end
  return rex.layout.block{
    flavor = SHELL_FLAVOR,
    options = options,
  }
end

function M.spawn_pane(opts)
  -- opts: session_id, kind ("window"|"split"|"detached"|"layer"), label, window_label,
  --       anchor_block_id, direction, side, focus, command, cwd, env, keep_open
  local layout = M.make_terminal_layout(opts)
  local sid = opts.session_id or rex.session_id
  local aok, aerr = M.ensure_attached(sid)
  if not aok then return nil, "failed to attach session " .. tostring(sid) .. ": " .. tostring(aerr) end
  local kind = opts.kind or "window"
  local res, err

  if kind == "detached" then
    local block_opts = (layout and layout.block and layout.block.options) or (layout and layout.options) or {}
    res, err = rex.session.new_block{
      session_id = sid,
      flavor = SHELL_FLAVOR,
      options = block_opts,
      label = opts.label,
    }
    if not res then return nil, err end
    local bid = res.block_id or (res.block_ids and res.block_ids[1])
    if opts.label and bid then
      pcall(function() rex.session.set_block_label{ session_id = sid, block_id = bid, label = opts.label } end)
    end
    return { block_id = bid, window_id = nil, session_id = sid, detached = true }
  elseif kind == "split" and opts.anchor_block_id then
    local split_args = {
      session_id = sid,
      anchor_id = opts.anchor_block_id,
      direction = opts.direction or "horizontal",
      side = opts.side or "after",
      focus = opts.focus == true,
      layout = layout,
    }
    if type(opts.ratio) == "number" and opts.ratio > 0 and opts.ratio < 1 then
      split_args.ratio = opts.ratio
    end
    res, err = rex.session.new_split(split_args)
  elseif kind == "layer" and opts.window_id then
    res, err = rex.session.new_layer{
      session_id = sid,
      window_id = opts.window_id,
      focus = opts.focus == true,
      layout = layout,
    }
  else
    res, err = rex.session.new_window{
      session_id = sid,
      window_label = opts.window_label or opts.label,
      focus = opts.focus == true,
      layout = layout,
    }
  end

  if not res then return nil, err end
  local bid = (res.block_ids and res.block_ids[1]) or res.block_id
  if opts.label and bid then
    rex.session.set_block_label{ session_id = sid, block_id = bid, label = opts.label }
  end
  if opts.window_label and res.window_id then
    rex.session.set_window_label{ session_id = sid, window_id = res.window_id, label = opts.window_label }
  end
  return {
    block_id = bid,
    window_id = res.window_id,
    layer_id = res.layer_id,
    session_id = sid,
    detached = false,
  }
end

function M.detach_block(session_id, block_id)
  if not block_id then return nil, "missing block_id" end
  local sid = session_id or rex.session_id
  M.ensure_attached(sid)
  return rex.call("session.detach_block", {
    session_id = sid,
    block_id = block_id,
  })
end

function M.reveal_block(session_id, block_id, anchor_window_id)
  if not block_id then return nil, "missing block_id" end
  local sid = session_id or rex.session_id
  M.ensure_attached(sid)
  local blocks = M.list_blocks(sid)
  local found
  if blocks then
    for _, b in ipairs(blocks) do
      if b.block_id == block_id then found = b; break end
    end
  end
  if found and found.window_id then
    rex.session.focus_block{ session_id = sid, block_id = block_id }
    return true
  end
  -- If detached, place it beside the active/anchor window's focused block so the human can interact with it
  local v = M.view(sid)
  local target_block = nil
  if v and v.windows then
    local want_win = anchor_window_id or v.active_window_id
    for _, w in ipairs(v.windows) do
      if want_win and w.window_id == want_win and w.focused_block_id then
        target_block = w.focused_block_id
        break
      end
    end
    if not target_block and v.windows[1] then
      target_block = v.windows[1].focused_block_id
    end
  end
  if target_block and target_block ~= block_id then
    rex.session.move_block{
      session_id = sid,
      block_id = block_id,
      anchor_block_id = target_block,
      direction = "horizontal",
      side = "after",
      ratio = 0.5,
    }
    rex.session.focus_block{ session_id = sid, block_id = block_id }
    return true
  end
  return nil, "no anchor block available to reveal detached block"
end

function M.close_block(session_id, block_id)
  if not block_id then return nil, "missing block_id" end
  local sid = session_id or rex.session_id
  M.ensure_attached(sid)
  return rex.call("block.close", {
    session_id = sid,
    block_id = block_id,
  })
end

function M.resize_pane(opts)
  if type(opts) ~= "table" or not opts.before_block_id or not opts.after_block_id then
    return nil, "missing before_block_id or after_block_id"
  end
  local ratio = tonumber(opts.ratio)
  if not ratio or ratio <= 0 or ratio >= 1 then
    return nil, "invalid ratio: " .. tostring(opts.ratio)
  end
  local sid = opts.session_id or rex.session_id
  M.ensure_attached(sid)
  return rex.call("session.resize_pane", {
    session_id = sid,
    direction = opts.direction or "vertical",
    before_block_id = opts.before_block_id,
    after_block_id = opts.after_block_id,
    ratio = ratio,
  })
end

function M.create_session(label, cwd, window_label, opts)
  opts = opts or {}
  local args = { label = label }
  if window_label or cwd or opts.command then
    local layout_opts = {
      cwd = cwd,
      command = opts.command,
      keep_open = opts.keep_open == true,
    }
    args.initial_windows = {
      {
        window_label = window_label or "Main",
        layout = M.make_terminal_layout(layout_opts),
      },
    }
  end
  return rex.call("session.create", args)
end

function M.list_sessions()
  return rex.call("session.list", {})
end

function M.destroy_session(session_id)
  if not session_id or session_id == "" then return nil, "missing session_id" end
  local aok, aerr = M.ensure_attached(session_id)
  if not aok then return nil, aerr end
  return rex.call("session.destroy", { session_id = session_id })
end

function M.focus_session_on_clients(session_id, window_id)
  local cres = rex.call("client.list", {})
  local focused = 0
  local errs = {}
  if not cres or not cres.clients then
    return { focused = 0, errors = { "client.list unavailable" } }
  end
  local action_args = { session_id = session_id }
  if window_id and window_id ~= "" then
    action_args.window_id = window_id
  end
  for _, c in ipairs(cres.clients) do
    if c.info and c.info.kind == "app" then
      local ok, res, rerr = pcall(function()
        return rex.call("client.perform", {
          client_id = c.client_id,
          action = "session.select",
          args = action_args,
        })
      end)
      if ok and res ~= nil then
        focused = focused + 1
      else
        local label = c.info.label or c.client_id
        errs[#errs + 1] = label .. ": " .. tostring(ok and rerr or res)
      end
    end
  end
  return { focused = focused, errors = errs }
end

M.flatten_blocks = flatten_blocks

return M
