-- rex-bridge.rex: the only module that spawns `rex`.
--
-- Rules (checked against Rex API revision 31):
-- * Every call passes `-s B` with B = $REX_BLOCK. The CLI resolves the block's current
--   session, also after its tab moved to another session. REX_SESSION is not used.
-- * Never a session_id in a payload: a block id there is rejected (exit 2) and a stale
--   session id gives code=conflict. call() refuses such a payload before spawning.
-- * Payload text goes through stdin JSON, never argv.
-- * All calls are async. Callbacks always run on the main loop (vim.schedule), never
--   inside the luv callback, and never synchronously inside call().
-- * Every error reaches the callback as { code, msg }. Nothing is swallowed.

---@class RexBridgeRexError
---@field code string    server code (not_found, conflict, ...), "target_gone", "bad_json",
---                      "bad_payload", "spawn_failed", "not_configured", "timeout",
---                      "signal_<n>" or "exit_<n>"
---@field msg string     one line for the user
---@field stderr? string full stderr, when a process ran

---@alias RexBridgeCallback fun(result: unknown|nil, err: RexBridgeRexError|nil)
---@alias RexBridgeCall fun(cb: RexBridgeCallback)

---@class RexBridgeProcessResult
---@field code integer
---@field signal? integer
---@field stdout? string
---@field stderr? string

---@class RexBridgeProcessHandle
---@field kill fun(self: RexBridgeProcessHandle, signal: integer|string)

---A vim.system-compatible spawner. Tests inject a fake one.
---@alias RexBridgeRunner fun(cmd: string[], opts: table, on_exit: fun(r: RexBridgeProcessResult)): RexBridgeProcessHandle

---@class RexBridgeRexConfig
---@field bin string             absolute path of the rex binary (vim.fn.exepath("rex"))
---@field block string           $REX_BLOCK, e.g. "block:01a2..."
---@field runner? RexBridgeRunner defaults to vim.system

---@class RexBridgeStream
---@field stop fun()             kill the process; on_exit still runs once, with nil

local log = require("rex-bridge.log")

local M = {}

-- `--timeout` limits the CLI's own request; the process timeout is a backstop in case
-- the CLI hangs before it applies its own limit.
M.CALL_CLI_TIMEOUT = "3s"
M.CALL_PROCESS_TIMEOUT_MS = 5000
-- A config action may run 30 s; the server then stops it.
M.ACTION_CLI_TIMEOUT = "30s"
M.ACTION_PROCESS_TIMEOUT_MS = 35000
-- After SIGTERM, wait this long before SIGKILL. The same pattern as rex.exec's own
-- timeout (TERM, then KILL later; checked against Rex API revision 31).
M.KILL_GRACE_MS = 500

local SIGTERM = 15
local SIGKILL = 9

---@type RexBridgeRexConfig|nil
local current = nil

---@param cfg RexBridgeRexConfig
---@return boolean ok
---@return string|nil err
function M.configure(cfg)
  if type(cfg) ~= "table" then
    return false, "configure: expected a table"
  end
  if type(cfg.bin) ~= "string" or cfg.bin == "" then
    return false, "configure: bin must be a non-empty string"
  end
  if type(cfg.block) ~= "string" or not cfg.block:match("^block:") then
    return false, "configure: block must be a block id (block:...), got " .. vim.inspect(cfg.block)
  end
  if cfg.runner ~= nil and type(cfg.runner) ~= "function" then
    return false, "configure: runner must be a function"
  end
  current = { bin = cfg.bin, block = cfg.block, runner = cfg.runner }
  return true, nil
end

---Forget the configuration (Rex features off).
function M.reset()
  current = nil
end

---@return boolean
function M.is_configured()
  return current ~= nil
end

---@return RexBridgeRexConfig|nil
function M.get_config()
  return current
end

---@param text string
---@return string|nil
local function first_line(text)
  for line in text:gmatch("[^\r\n]+") do
    local trimmed = vim.trim(line)
    if trimmed ~= "" then
      return trimmed
    end
  end
  return nil
end

---A process failed when it exited non-zero OR was killed by a signal.
---Gotcha: libuv reports code 0 for a process killed by a signal, so the code alone
---is not enough.
---@param r RexBridgeProcessResult
---@return boolean
function M.failed(r)
  return r.code ~= 0 or (r.signal ~= nil and r.signal ~= 0)
end

---Classify a failed rex process from its stderr.
---The exit status is NOT used to pick the class: exit 3 is both not_found and a missing
---CLI target, and exit 1 is both bad_request and an unknown action. It only names the
---fallback class when stderr has no recognizable marker.
---@param r RexBridgeProcessResult
---@return RexBridgeRexError
function M.classify(r)
  local stderr = r.stderr or ""
  -- Server errors end with "(status=NNN code=<name>)".
  local code = stderr:match("code=([%w_]+)")
  -- A missing target found by the CLI has no code= (exit 3):
  -- `session target "block:…" not found: no open block has ID …`.
  if code == nil and stderr:find('target "[^"]*" not found') then
    code = "target_gone"
  end
  -- "timeout" is never derived here: the exit status of a timed-out rex is 130
  -- ("Error: interrupted"), the same as any SIGTERM. run_json() tracks the timeout itself.
  if code == nil then
    if r.signal ~= nil and r.signal ~= 0 then
      code = "signal_" .. tostring(r.signal)
    else
      code = "exit_" .. tostring(r.code) -- exit_2 = CLI usage error
    end
  end
  local msg = first_line(stderr)
    or ("rex exited with code %s, signal %s and no stderr"):format(tostring(r.code), tostring(r.signal or 0))
  return { code = code, msg = msg, stderr = stderr }
end

---Decode a successful reply. JSON null at the top level becomes nil.
---@param stdout string|nil
---@return unknown|nil value
---@return RexBridgeRexError|nil err
function M.decode(stdout)
  if stdout == nil or vim.trim(stdout) == "" then
    return nil, { code = "bad_json", msg = "rex printed nothing on stdout" }
  end
  local ok, value = pcall(vim.json.decode, stdout, { luanil = { object = true, array = true } })
  if not ok then
    return nil, { code = "bad_json", msg = tostring(value) }
  end
  if value == vim.NIL then
    return nil, nil
  end
  return value, nil
end

---Normalize call args to a JSON object. nil and {} become vim.empty_dict(), so they
---encode as {} and not [].
---@param args table|nil
---@param what string  name used in error messages
---@return table|nil args
---@return RexBridgeRexError|nil err
function M.normalize_args(args, what)
  if args == nil then
    return vim.empty_dict(), nil
  end
  if type(args) ~= "table" then
    return nil, { code = "bad_payload", msg = ("%s must be a table, got %s"):format(what, type(args)) }
  end
  if next(args) == nil then
    return vim.empty_dict(), nil
  end
  if vim.islist(args) then
    return nil, { code = "bad_payload", msg = what .. " must be a JSON object, got a list" }
  end
  return args, nil
end

---Deliver a result on the main loop, never synchronously.
---@param cb RexBridgeCallback
---@param value unknown|nil
---@param err RexBridgeRexError|nil
local function deliver(cb, value, err)
  vim.schedule(function()
    cb(value, err)
  end)
end

---@return RexBridgeRunner
local function runner()
  return (current and current.runner) or vim.system
end

---Spawn a process. A spawn error (vim.system raises, e.g. ENOENT) becomes an error
---result for the caller instead of an exception.
---@param cmd string[]
---@param opts table
---@param on_exit fun(r: RexBridgeProcessResult)
---@return RexBridgeProcessHandle|nil handle
---@return RexBridgeRexError|nil err
local function spawn(cmd, opts, on_exit)
  local ok, handle_or_err = pcall(runner(), cmd, opts, on_exit)
  if not ok then
    return nil, { code = "spawn_failed", msg = tostring(handle_or_err) }
  end
  return handle_or_err, nil
end

---Stop and close a luv timer. Safe to call twice and from a fast event.
---@param timer uv.uv_timer_t|nil
local function close_timer(timer)
  if timer ~= nil and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

---Run fn once after ms, from a luv timer (fast event).
---@param ms integer
---@param fn fun()
---@return uv.uv_timer_t
local function after(ms, fn)
  local timer = assert(vim.uv.new_timer())
  timer:start(ms, 0, function()
    close_timer(timer)
    fn()
  end)
  return timer
end

---Send a signal. A handle whose process already exited raises; that is logged, not
---raised, because it only means the process won the race.
---@param handle RexBridgeProcessHandle
---@param signal integer
---@param what string  name for the log
local function send_signal(handle, signal, what)
  local ok, kill_err = pcall(handle.kill, handle, signal)
  if not ok then
    log.debug(what .. ": kill after exit", { signal = signal, err = tostring(kill_err) })
  end
end

---SIGTERM now, SIGKILL after KILL_GRACE_MS unless the process exited by then.
---on_kill runs (in a fast event) right after the SIGKILL is sent.
---@param handle RexBridgeProcessHandle
---@param has_exited fun(): boolean
---@param what string
---@param on_kill? fun()
---@return uv.uv_timer_t grace_timer
local function terminate(handle, has_exited, what, on_kill)
  send_signal(handle, SIGTERM, what)
  return after(M.KILL_GRACE_MS, function()
    if has_exited() then
      return
    end
    log.warn(what .. ": process ignored SIGTERM, sending SIGKILL", { grace_ms = M.KILL_GRACE_MS })
    send_signal(handle, SIGKILL, what)
    if on_kill ~= nil then
      on_kill()
    end
  end)
end

---@param timeout_ms integer
---@param stderr string|nil
---@return RexBridgeRexError
local function timeout_error(timeout_ms, stderr)
  return { code = "timeout", msg = ("rex did not finish within %d ms"):format(timeout_ms), stderr = stderr }
end

---Run one short rex process with JSON on stdin and decode its JSON reply.
---
---Gotcha: the process timeout is ours, not vim.system's `timeout` option. That option
---only sends SIGTERM and reports code 124 only for exit 0/1 (nvim 0.11 _system.lua),
---but rex catches SIGTERM and exits 130 "Error: interrupted", and a blocked rex can
---ignore SIGTERM so the exit callback never runs. So: our timer, TERM, then KILL, and
---the caller hears "timeout" whatever the exit status, at the latest after
---timeout_ms + KILL_GRACE_MS.
---@param cmd string[]
---@param stdin string
---@param timeout_ms integer
---@param cb RexBridgeCallback
local function run_json(cmd, stdin, timeout_ms, cb)
  local exited = false
  local timed_out = false
  local answered = false
  ---@type uv.uv_timer_t|nil
  local deadline = nil
  ---@type uv.uv_timer_t|nil
  local grace = nil

  ---Answer once, on the main loop. A late process exit after a timeout answer is logged.
  ---@param value unknown|nil
  ---@param err RexBridgeRexError|nil
  local function answer(value, err)
    vim.schedule(function()
      if answered then
        log.debug("rex: process exited after its timeout was reported", { cmd = cmd })
        return
      end
      answered = true
      cb(value, err)
    end)
  end

  local handle, spawn_err = spawn(cmd, { stdin = stdin, text = true }, function(r)
    exited = true
    close_timer(deadline)
    close_timer(grace)
    if timed_out then
      answer(nil, timeout_error(timeout_ms, r.stderr))
      return
    end
    if M.failed(r) then
      answer(nil, M.classify(r))
      return
    end
    answer(M.decode(r.stdout))
  end)
  if handle == nil then
    deliver(cb, nil, spawn_err)
    return
  end
  if exited then
    return -- a runner that answered synchronously needs no backstop
  end
  deadline = after(timeout_ms, function()
    if exited then
      return
    end
    timed_out = true
    log.warn("rex: process timeout, terminating", { timeout_ms = timeout_ms, cmd = cmd })
    grace = terminate(
      handle,
      function()
        return exited
      end,
      "rex",
      function()
        -- Even SIGKILL may not end the exit callback quickly (pipes held open by a
        -- child); the caller must not wait on it.
        answer(nil, timeout_error(timeout_ms, nil))
      end
    )
  end)
end

---@param cb RexBridgeCallback
---@return boolean ok
local function ensure_configured(cb)
  if current == nil then
    deliver(cb, nil, { code = "not_configured", msg = "Rex features are off (not in a Rex pane, or rex not found)" })
    return false
  end
  return true
end

---Build the argv and stdin for `rex api call`. Pure; exposed for tests.
---@param method string
---@param args table|nil
---@return string[]|nil cmd
---@return string|nil stdin
---@return RexBridgeRexError|nil err
function M.build_call(method, args)
  if current == nil then
    return nil, nil, { code = "not_configured", msg = "rex is not configured" }
  end
  if type(method) ~= "string" or method == "" then
    return nil, nil, { code = "bad_payload", msg = "method must be a non-empty string" }
  end
  local payload, args_err = M.normalize_args(args, "args")
  if payload == nil then
    return nil, nil, args_err
  end
  if payload.session_id ~= nil then
    return nil,
      nil,
      {
        code = "bad_payload",
        msg = "session_id must not be set in a payload; the session comes from -s $REX_BLOCK",
      }
  end
  local ok, stdin = pcall(vim.json.encode, payload)
  if not ok then
    return nil, nil, { code = "bad_payload", msg = "cannot encode args: " .. tostring(stdin) }
  end
  local cmd = {
    current.bin,
    -- Never let a bridge call start a missing server.
    "--autostart=false",
    "--timeout",
    M.CALL_CLI_TIMEOUT,
    "api",
    "call",
    "-s",
    current.block,
    method,
    "-",
  }
  return cmd, stdin, nil
end

---Call one server API method: `rex api call -s B METHOD -` with args as JSON on stdin.
---@param method string
---@param args table|nil
---@param cb RexBridgeCallback
function M.call(method, args, cb)
  if not ensure_configured(cb) then
    return
  end
  local cmd, stdin, err = M.build_call(method, args)
  if cmd == nil or stdin == nil then
    deliver(cb, nil, err)
    return
  end
  run_json(cmd, stdin, M.CALL_PROCESS_TIMEOUT_MS, cb)
end

---Call a terminal block method by short name (process, modes, format, write, ...)
---through block.method (one generic API method for every terminal method used here).
---@param block_id string
---@param method string
---@param args table|nil
---@param cb RexBridgeCallback
function M.block(block_id, method, args, cb)
  if type(block_id) ~= "string" or block_id == "" then
    deliver(cb, nil, { code = "bad_payload", msg = "block_id must be a non-empty string" })
    return
  end
  local inner, args_err = M.normalize_args(args, "block args")
  if inner == nil then
    deliver(cb, nil, args_err)
    return
  end
  M.call("block.method", { block_id = block_id, method = method, args = inner }, cb)
end

---A call that answers twice is a bug in that call; it must not finish all() early.
---@param index integer
local function log_double_callback(index)
  log.error("rex.all: call answered twice, second answer ignored", { index = index })
end

---Run calls in parallel. cb(results, first_err) runs once, after the last call.
---results[i] belongs to calls[i]; first_err is the first error to arrive.
---@param calls RexBridgeCall[]
---@param cb fun(results: (unknown|nil)[], first_err: RexBridgeRexError|nil)
function M.all(calls, cb)
  local pending = #calls
  local results = {}
  local first_err = nil
  if pending == 0 then
    -- Without this the callback would never run.
    vim.schedule(function()
      cb({}, nil)
    end)
    return
  end
  for i, c in ipairs(calls) do
    local done = false
    c(function(value, err)
      if done then
        log_double_callback(i)
        return
      end
      done = true
      results[i] = value
      first_err = first_err or err
      pending = pending - 1
      if pending == 0 then
        cb(results, first_err)
      end
    end)
  end
end

---Build the argv for `rex do`. Pure; exposed for tests.
---@param action string
---@return string[]|nil cmd
---@return RexBridgeRexError|nil err
function M.build_action(action)
  if current == nil then
    return nil, { code = "not_configured", msg = "rex is not configured" }
  end
  if type(action) ~= "string" or not action:match("^[%w_.]+$") then
    return nil, { code = "bad_payload", msg = "bad action name: " .. vim.inspect(action) }
  end
  -- Both -s and -b: -b alone looks only in REX_BLOCK's session; both work from
  -- anywhere.
  return {
    current.bin,
    "--autostart=false",
    "--timeout",
    M.ACTION_CLI_TIMEOUT,
    "do",
    "--json",
    "-s",
    current.block,
    "-b",
    current.block,
    action,
    -- Args go as a JSON object on stdin, not as k=v argv, following the rule
    -- "text goes through stdin JSON, never argv".
    "--args",
    "-",
  },
    nil
end

---@class RexBridgeActionOpts
---@field process_timeout_ms? integer  backstop for this call; default ACTION_PROCESS_TIMEOUT_MS.
---                                    For actions that answer at once (bridge_status), so a
---                                    hung rex does not hold :checkhealth for 35 s.

---Run a Rex config action on our own block: `rex do --json -s B -b B ACTION --args -`.
---@param action string
---@param args table|nil
---@param cb RexBridgeCallback
---@param opts? RexBridgeActionOpts
function M.do_action(action, args, cb, opts)
  if not ensure_configured(cb) then
    return
  end
  local timeout_ms = M.ACTION_PROCESS_TIMEOUT_MS
  if opts ~= nil and opts.process_timeout_ms ~= nil then
    if type(opts.process_timeout_ms) ~= "number" or opts.process_timeout_ms <= 0 then
      deliver(cb, nil, { code = "bad_payload", msg = "process_timeout_ms must be a positive number" })
      return
    end
    timeout_ms = opts.process_timeout_ms
  end
  local cmd, cmd_err = M.build_action(action)
  if cmd == nil then
    deliver(cb, nil, cmd_err)
    return
  end
  local payload, args_err = M.normalize_args(args, "action args")
  if payload == nil then
    deliver(cb, nil, args_err)
    return
  end
  local ok, stdin = pcall(vim.json.encode, payload)
  if not ok then
    deliver(cb, nil, { code = "bad_payload", msg = "cannot encode action args: " .. tostring(stdin) })
    return
  end
  run_json(cmd, stdin, timeout_ms, cb)
end

---Split a chunk into complete lines, keeping the unfinished tail.
---@param buffer string  unfinished text from earlier chunks
---@param chunk string
---@return string[] lines
---@return string rest
function M.split_lines(buffer, chunk)
  local text = buffer .. chunk
  local lines = {}
  local start = 1
  while true do
    local nl = text:find("\n", start, true)
    if nl == nil then
      break
    end
    local line = text:sub(start, nl - 1):gsub("\r$", "")
    table.insert(lines, line)
    start = nl + 1
  end
  return lines, text:sub(start)
end

---Start the one long-lived `rex events -s B --json` process (used by watch.lua).
---on_line gets each stdout line on the main loop. on_exit runs once, on the main
---loop, with nil for a clean exit or the classified error.
---@param on_line fun(line: string)
---@param on_exit fun(err: RexBridgeRexError|nil)
---@return RexBridgeStream|nil stream
---@return RexBridgeRexError|nil err
function M.stream(on_line, on_exit)
  if current == nil then
    return nil, { code = "not_configured", msg = "rex is not configured" }
  end
  local rest = ""
  local stderr_chunks = {}
  local exited = false
  -- Set by stop(). rex exits 130 "Error: interrupted" on SIGTERM, so a
  -- deliberate stop cannot be told apart from a crash by the exit status.
  local stopping = false
  ---@type uv.uv_timer_t|nil
  local grace = nil
  local cmd = { current.bin, "--autostart=false", "events", "-s", current.block, "--json" }
  local handle, spawn_err = spawn(cmd, {
    text = true,
    stdout = function(read_err, chunk)
      if read_err ~= nil then
        log.error("rex events: stdout read error", { err = read_err })
        return
      end
      if chunk == nil then
        return
      end
      local lines
      lines, rest = M.split_lines(rest, chunk)
      if #lines > 0 then
        vim.schedule(function()
          for _, line in ipairs(lines) do
            on_line(line)
          end
        end)
      end
    end,
    stderr = function(read_err, chunk)
      if read_err ~= nil then
        log.error("rex events: stderr read error", { err = read_err })
        return
      end
      if chunk ~= nil then
        table.insert(stderr_chunks, chunk)
      end
    end,
  }, function(r)
    exited = true
    close_timer(grace)
    if rest ~= "" then
      -- Each event is one JSON line; an unterminated tail is a cut-off event.
      log.debug("rex events: dropped unterminated last line", { line = rest })
      rest = ""
    end
    vim.schedule(function()
      -- stderr went to our callback, so r.stderr is empty; rebuild it for classify.
      local result = { code = r.code, signal = r.signal, stderr = table.concat(stderr_chunks) }
      if stopping then
        log.debug("rex events: stopped", { code = r.code, signal = r.signal })
        on_exit(nil)
        return
      end
      if M.failed(result) then
        on_exit(M.classify(result))
        return
      end
      on_exit(nil)
    end)
  end)
  if handle == nil then
    return nil, spawn_err
  end
  return {
    stop = function()
      if stopping or exited then
        return
      end
      stopping = true
      grace = terminate(handle, function()
        return exited
      end, "rex events")
    end,
  },
    nil
end

return M
