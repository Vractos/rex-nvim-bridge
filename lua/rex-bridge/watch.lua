-- rex-bridge.watch: the one `rex events -s $REX_BLOCK --json` stream per Neovim.
-- Other modules never spawn their own stream: they get events through the handlers
-- given to start().
--
-- Gotchas (checked against Rex API revision 31 on a scratch server):
-- * The stream does NOT exit when its session dies. A destroyed session gives a
--   top-level {"type":"session_destroyed"} line and the process keeps running. After
--   a tab move the stream keeps following the OLD session, which reports
--   window_closed and block_closed for every block of the moved tab, our own
--   REX_BLOCK included. Both mean "stale stream": kill it, check our block with
--   session.view, and start a new stream (`-s B` then resolves to the new session).
-- * Every rex CLI call by anyone in the session adds a client_connected /
--   client_disconnected pair (plus client_connection_changed, block_owner_changed,
--   size_changed). Those lines are dropped with a plain string.find before any JSON
--   decode: a guard run causes 8-10 of them.
-- * Block events are wrapped twice: session_event -> block_event, with the kind in
--   event.payload.name and the block in event.payload.block_id. The root
--   program_status record has id "" in events.
-- * The cache fed by these events is for display and release triggers only. The
--   pre-send guard always reads fresh state.

local log = require("rex-bridge.log")
local rex = require("rex-bridge.rex")

---@alias RexBridgeWatchState "off"|"up"|"down"|"stopped"

---@class RexBridgeWatchEvent  one decoded event, flattened for dispatch
---@field kind string          block event name (process_changed, ...) or event type (block_closed, ...)
---@field block_id? string
---@field window_id? string
---@field session_id? string
---@field payload table        the innermost payload

---@class RexBridgeWatchHandlers
---@field on_status? fun(block_id: string, id: string, record: table, reason: string|nil)
---@field on_status_removed? fun(block_id: string, ids: string[], reason: string|nil)
---@field on_process? fun(block_id: string, foreground: table|nil)
---@field on_gone? fun(block_id: string, kind: string)
---@field invalidate_view? fun()
---@field resync? fun()   after a restart: events may be missing (full rescan); else invalidate_view
---@field poll? fun(cb: fun(ok: boolean))   fallback poll while the stream is down
---@field on_state? fun(state: RexBridgeWatchState)

---@class RexBridgeWatchOpts
---@field handlers RexBridgeWatchHandlers
---@field own_block string     $REX_BLOCK

local M = {}

-- Restart delays after the stream exits on its own (1, 2, 4 ... 30 s).
M.BACKOFF_MS = { 1000, 2000, 4000, 8000, 16000, 30000 }
-- Fallback poll period while the stream is down and Neovim has focus.
M.POLL_MS = 2000

-- Lines with these exact JSON fragments are noise. Matching the
-- quoted `"type":"…"` / `"name":"…"` pair, not the bare word, so a message text that
-- only mentions the word (it would be escaped as \"…\") is never dropped.
M.NOISE = {
  '"type":"client_connected"',
  '"type":"client_disconnected"',
  '"type":"client_connection_changed"',
  '"type":"block_owner_changed"',
  '"name":"size_changed"',
}

-- Events that change the layout: the agents cache re-reads session.view (debounced
-- there). session_view_changed follows almost every session event (docs, Events).
local VIEW_EVENTS = {
  block_created = true,
  session_view_changed = true,
  window_closed = true,
  window_created = true,
  active_window_changed = true,
}

---@class RexBridgeWatchRun   state of one start() .. stop() lifetime
---@field opts RexBridgeWatchOpts
---@field stream RexBridgeStream|nil
---@field generation integer      bumped on every (re)start; old stream callbacks check it
---@field state RexBridgeWatchState
---@field attempt integer          restarts since the last good line
---@field restart_timer uv.uv_timer_t|nil
---@field poll_timer uv.uv_timer_t|nil
---@field poll_ok boolean|nil      result of the last fallback poll (nil = none yet)
---@field poll_inflight boolean    a fallback poll has not answered yet
---@field focused boolean
---@field own_window string|nil
---@field augroup integer|nil

---@type RexBridgeWatchRun|nil
local run = nil

-- ---------------------------------------------------------------------------
-- Pure parts (unit-tested on recorded rev 31 lines)
-- ---------------------------------------------------------------------------

---True for a noise line. Plain find, no pattern, no decode: noise lines are frequent.
---@param line string
---@return boolean
function M.is_noise(line)
  for _, fragment in ipairs(M.NOISE) do
    if line:find(fragment, 1, true) then
      return true
    end
  end
  return false
end

---Decode one stream line and flatten it. Returns nil for noise, blank lines and
---lines that are not events; err is set only for a line that failed to decode.
---@param line string
---@return RexBridgeWatchEvent|nil event
---@return string|nil err
function M.parse(line)
  if line == "" or M.is_noise(line) then
    return nil, nil
  end
  local ok, decoded = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
  if not ok then
    return nil, tostring(decoded)
  end
  if type(decoded) ~= "table" or type(decoded.type) ~= "string" then
    return nil, "not an event object"
  end
  local payload = type(decoded.payload) == "table" and decoded.payload or {}
  if decoded.type == "session_destroyed" then
    return { kind = "session_destroyed", session_id = payload.session_id, payload = payload }, nil
  end
  if decoded.type ~= "session_event" then
    -- Server-wide events never reach a `-s` stream today; ignore new ones quietly.
    return nil, nil
  end
  local event = type(payload.event) == "table" and payload.event or {}
  local inner = type(event.payload) == "table" and event.payload or {}
  if event.type == "block_event" then
    if type(inner.name) ~= "string" then
      return nil, "block_event without a name"
    end
    return {
      kind = inner.name,
      block_id = inner.block_id,
      session_id = payload.session_id,
      payload = type(inner.payload) == "table" and inner.payload or {},
    },
      nil
  end
  if type(event.type) ~= "string" then
    return nil, "session_event without an event type"
  end
  return {
    kind = event.type,
    block_id = inner.block_id,
    window_id = inner.window_id,
    session_id = payload.session_id,
    payload = inner,
  },
    nil
end

---Does this event mean the stream follows a session we are no longer in?
---@param ev RexBridgeWatchEvent
---@param own_block string
---@param own_window string|nil
---@return boolean
function M.is_stale(ev, own_block, own_window)
  if ev.kind == "session_destroyed" then
    return true
  end
  if ev.kind == "block_closed" and ev.block_id == own_block then
    return true
  end
  if ev.kind == "window_closed" and own_window ~= nil and ev.window_id == own_window then
    return true
  end
  return false
end

---Call the handler for one event. Own-block events other than staleness are not
---dispatched (Neovim is never an agent).
---@param ev RexBridgeWatchEvent
---@param handlers RexBridgeWatchHandlers
---@param own_block string
function M.dispatch(ev, handlers, own_block)
  local kind = ev.kind
  if VIEW_EVENTS[kind] then
    if handlers.invalidate_view then
      handlers.invalidate_view()
    end
    return
  end
  local block = ev.block_id
  if type(block) ~= "string" or block == own_block then
    return
  end
  local p = ev.payload
  if kind == "program_status_changed" then
    if handlers.on_status and type(p.record) == "table" then
      -- Root record: id "" in events; nil is treated the same.
      handlers.on_status(block, type(p.id) == "string" and p.id or "", p.record, p.reason)
    end
  elseif kind == "program_status_removed" then
    if handlers.on_status_removed then
      handlers.on_status_removed(block, type(p.ids) == "table" and p.ids or {}, p.reason)
    end
  elseif kind == "process_changed" then
    if handlers.on_process then
      handlers.on_process(block, type(p.foreground) == "table" and p.foreground or nil)
    end
  elseif kind == "child_exited" or kind == "block_closed" then
    -- A block can "close" in this stream only because its tab moved: the
    -- handler must re-check before clearing anything.
    if handlers.on_gone then
      handlers.on_gone(block, kind)
    end
  end
end

---Delay before restart number `attempt` (1-based).
---@param attempt integer
---@return integer ms
function M.backoff_ms(attempt)
  local i = math.max(1, math.min(attempt, #M.BACKOFF_MS))
  return M.BACKOFF_MS[i]
end

-- ---------------------------------------------------------------------------
-- The stream's lifetime
-- ---------------------------------------------------------------------------

---@param timer uv.uv_timer_t|nil
local function close_timer(timer)
  if timer ~= nil and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

---@param r RexBridgeWatchRun
---@param state RexBridgeWatchState
local function set_state(r, state)
  if r.state == state then
    return
  end
  log.debug("watch: state " .. r.state .. " -> " .. state)
  r.state = state
  if state ~= "down" then
    close_timer(r.poll_timer)
    r.poll_timer = nil
    r.poll_ok = nil
  end
  local on_state = r.opts.handlers.on_state
  if on_state then
    on_state(state)
  end
end

local start_stream -- forward declaration

---Run the fallback poll once, if the stream is still down and Neovim has focus.
---@param r RexBridgeWatchRun
local function poll_once(r)
  if run ~= r or r.state ~= "down" or not r.focused then
    return
  end
  local poll = r.opts.handlers.poll
  if poll == nil or r.poll_inflight then
    return -- one poll at a time: a slow server must not get overlapping polls
  end
  r.poll_inflight = true
  poll(function(ok)
    r.poll_inflight = false
    if run ~= r then
      return
    end
    local changed = r.poll_ok ~= ok
    r.poll_ok = ok
    if changed and r.opts.handlers.on_state then
      r.opts.handlers.on_state(r.state)
    end
  end)
end

---Start the 2 s poll timer (stream down). Each tick checks focus itself.
---@param r RexBridgeWatchRun
local function start_poll(r)
  if r.poll_timer ~= nil then
    return
  end
  local timer = assert(vim.uv.new_timer())
  r.poll_timer = timer
  timer:start(0, M.POLL_MS, function()
    vim.schedule(function()
      poll_once(r)
    end)
  end)
end

---After the stream ended or went stale: is our block still there? target_gone means
---our block or its session is gone: stop for good. Any other answer
---(also a failed call: the server may be restarting) -> start again after `delay_ms`.
---@param r RexBridgeWatchRun
---@param delay_ms integer
---@param why string
local function check_then_restart(r, delay_ms, why)
  rex.call("session.view", nil, function(view, err)
    if run ~= r then
      return
    end
    if err ~= nil and err.code == "target_gone" then
      log.warn("watch: our block is gone, event stream stopped", { why = why, err = err.msg })
      set_state(r, "stopped")
      return
    end
    if view ~= nil then
      -- Events were missed while the stream was down or followed another session:
      -- the cache needs a full rescan, not the light one of a layout event.
      local resync = r.opts.handlers.resync or r.opts.handlers.invalidate_view
      if resync then
        resync()
      end
    end
    close_timer(r.restart_timer)
    if delay_ms <= 0 then
      r.restart_timer = nil
      start_stream(r)
      return
    end
    local timer = assert(vim.uv.new_timer())
    r.restart_timer = timer
    timer:start(delay_ms, 0, function()
      close_timer(timer)
      vim.schedule(function()
        if run == r and r.restart_timer == timer then
          r.restart_timer = nil
          start_stream(r)
        end
      end)
    end)
  end)
end

---@param r RexBridgeWatchRun
---@param generation integer
---@param line string
local function on_line(r, generation, line)
  if run ~= r or r.generation ~= generation then
    return -- a line from a stream we already replaced
  end
  local ev, err = M.parse(line)
  if err ~= nil then
    log.debug("watch: undecodable line dropped", { err = err, line = line:sub(1, 300) })
    return
  end
  if ev == nil then
    return
  end
  r.attempt = 0
  if r.state ~= "up" then
    set_state(r, "up")
  end
  if M.is_stale(ev, r.opts.own_block, r.own_window) then
    log.info("watch: stream follows a session we left; restarting", { kind = ev.kind })
    r.generation = r.generation + 1
    local old = r.stream
    r.stream = nil
    if old ~= nil then
      old.stop()
    end
    check_then_restart(r, 0, ev.kind)
    return
  end
  M.dispatch(ev, r.opts.handlers, r.opts.own_block)
end

---@param r RexBridgeWatchRun
---@param generation integer
---@param err RexBridgeRexError|nil
local function on_exit(r, generation, err)
  if run ~= r or r.generation ~= generation then
    return -- we stopped it ourselves (stale or stop())
  end
  r.stream = nil
  r.attempt = r.attempt + 1
  local delay = M.backoff_ms(r.attempt)
  log.warn("watch: event stream ended; restarting with backoff", {
    attempt = r.attempt,
    delay_ms = delay,
    code = err and err.code or nil,
    msg = err and err.msg or nil,
  })
  set_state(r, "down")
  start_poll(r)
  check_then_restart(r, delay, "exit")
end

---@param r RexBridgeWatchRun
start_stream = function(r)
  r.generation = r.generation + 1
  local generation = r.generation
  local stream, err = rex.stream(function(line)
    on_line(r, generation, line)
  end, function(exit_err)
    on_exit(r, generation, exit_err)
  end)
  if stream == nil then
    -- Spawn failed: treat it like an exit, so backoff and the poll apply.
    log.error("watch: cannot start rex events", { code = err and err.code, msg = err and err.msg })
    on_exit(r, generation, err)
    return
  end
  r.stream = stream
  -- An idle session may print nothing for a long time: a running stream is "up".
  set_state(r, "up")
end

---@param r RexBridgeWatchRun
local function create_autocmds(r)
  local group = vim.api.nvim_create_augroup("RexBridgeWatch", { clear = true })
  r.augroup = group
  vim.api.nvim_create_autocmd("FocusGained", {
    group = group,
    callback = function()
      r.focused = true
      poll_once(r)
    end,
  })
  vim.api.nvim_create_autocmd("FocusLost", {
    group = group,
    callback = function()
      r.focused = false
    end,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      M.stop()
    end,
  })
end

---Start the stream. A second start() replaces the first.
---@param opts RexBridgeWatchOpts
---@return boolean ok
---@return string|nil err
function M.start(opts)
  if type(opts) ~= "table" or type(opts.handlers) ~= "table" then
    return false, "watch.start: opts.handlers is required"
  end
  if type(opts.own_block) ~= "string" or not opts.own_block:match("^block:") then
    return false, "watch.start: own_block must be a block id"
  end
  if not rex.is_configured() then
    return false, "watch.start: Rex features are off"
  end
  M.stop()
  ---@type RexBridgeWatchRun
  local r = {
    opts = opts,
    stream = nil,
    generation = 0,
    state = "off",
    attempt = 0,
    focused = true,
    poll_ok = nil,
    poll_inflight = false,
  }
  run = r
  create_autocmds(r)
  start_stream(r)
  return true, nil
end

---Stop the stream, timers and autocmds. Safe to call when not started.
function M.stop()
  local r = run
  if r == nil then
    return
  end
  run = nil
  r.generation = r.generation + 1
  close_timer(r.restart_timer)
  close_timer(r.poll_timer)
  r.restart_timer, r.poll_timer = nil, nil
  if r.stream ~= nil then
    r.stream.stop()
    r.stream = nil
  end
  if r.augroup ~= nil then
    local ok, err = pcall(vim.api.nvim_del_augroup_by_id, r.augroup)
    if not ok then
      log.debug("watch: augroup already gone", { err = tostring(err) })
    end
  end
end

---Our own window id, once agents.lua knows it from session.view, so a window_closed
---for it counts as stale too.
---@param window_id string|nil
function M.set_own_window(window_id)
  if run ~= nil then
    run.own_window = window_id
  end
end

---@return RexBridgeWatchState state
---@return boolean|nil poll_ok  result of the last fallback poll while down
function M.status()
  if run == nil then
    return "off", nil
  end
  return run.state, run.poll_ok
end

return M
