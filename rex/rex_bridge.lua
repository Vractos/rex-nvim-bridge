-- rex_bridge.lua: the Rex half of rex-nvim-bridge.
--
-- Loaded inside the Rex server by ~/.config/rex/init.lua (the snippet in
-- rex/snippet.lua). It only defines actions and, when asked, key binds:
-- * bridge_status: the module's version and protocol, read by the Neovim side.
-- * bridge_panel (rex/rex_bridge/panel.lua, with its pure rules in
--   rex/rex_bridge/panel_rules.lua) and the opt-in Cmd keys (setup{ keys = true }).
-- * bridge_focus (rex/rex_bridge/focus.lua), used by Neovim's <leader>aj. It has
--   no key bind.
-- * Test-only actions (setup{ test_actions = true }): bridge_probe,
--   bridge_lock_test and bridge_key_probe.
-- This file also holds the STATE/rex.log writer and the inflight lock helper.
--
-- Every file under rex/rex_bridge/ follows the gotchas below; the module test checks
-- all of them for the banned calls.
--
-- Rex Lua gotchas (checked against Rex API revision 31 unless noted). Read these
-- before changing anything in this file:
--
-- * Never wrap anything that waits (rex.exec, rex.session.*, rex.ui.*) in pcall or
--   xpcall, and never reach it through the action-calling function rex offers for
--   that ("invoke"). Lua 5.1 cannot yield across them: a wait inside such a call
--   blocks every other Lua action and Lua key bind until it returns. A lock wrapped
--   that way let two runs through one after the other; without it, one got
--   "created" and one "busy". rex.* calls return nil, err and do not raise, so this
--   file checks every result instead. A test (tests/rex_module_spec.lua) fails if
--   the code of this file contains those calls.
-- * No loops that spin or poll. Pure Lua work also blocks other Lua actions (API
--   calls are still served).
-- * A config action may run 30 s, then the server stops it. Keep every rex.exec
--   timeout small (git 2 s here).
-- * Inside a config action the sleep, after, every, wait and stop functions of rex
--   are nil, rex.log does nothing, and rex.on is not run. Retries and waits stay in
--   Neovim. Errors go to STATE/rex.log through io.open(path, "a") (M.log below).
--   Script mode (rex do FILE) has all of those functions, so it is NOT a faithful
--   test of server Lua: scripts/test-rex.sh uses a scratch server.
-- * Each `rex config reload` builds a fresh Lua state: module tables (run counter,
--   inflight locks) reset. Within one load they persist between action runs.
-- * A reload while an action runs makes that action fail with `conflict`.
-- * rex.action needs `title`; without it the action is not defined. A bad rex.action
--   or rex.bind call is reported by `rex config check` but returns nothing (it
--   cannot be detected from Lua; checked on a scratch server).
-- * Declared args are typed (`n=abc` gives "expected a number") and an undeclared
--   arg fails when others are declared. A required (no "?") arg that is missing is
--   NOT rejected on rev 31 (scratch server: the action ran with args = {}), so every
--   action checks its own required args. `args = {}` accepts anything.
-- * The server's PATH is /usr/bin:/bin:/usr/sbin:/sbin. rex.exec uses absolute
--   paths only. io.popen and os.execute raise errors.
-- * Lua 5.1: f:read("*a"); io.open, os.rename work; new files get mode 0600.
-- * rex.exec timeout sends SIGTERM, then SIGKILL 2 s later; fractional seconds
--   work. A non-zero exit is a result (r.ok == false), not an error; r == nil
--   only when the program never ran.
-- * Action ctx from the CLI is {session_id, block_id, client_id, origin = "api"};
--   block_id is the -b block. On a key press: block_id = the focused pane,
--   origin = "key" (checked on rev 31 by pressing the keys in the real app).
-- * Key binds go live in the user's real Rex at the next reload or restart (the
--   real init.lua loads this file). So keys are opt-in: setup() with no options
--   binds nothing.
-- * A top-level error() in init.lua fails the whole file and turns off resume
--   trust. setup() raises on bad options on purpose: the snippet's load-time pcall
--   catches it (that pcall is fine: nothing waits at load time).

local M = {}

M.VERSION = "0.1.0"
-- The shape of what the actions return. The Neovim side reads it from bridge_status;
-- it changes only when a result field changes meaning or goes away.
M.PROTOCOL = 1

-- An inflight entry older than this is ignored, so a Lua error that ended an action
-- before finish() can never leave a lock stuck.
M.LOCK_MAX_AGE_S = 10

-- Absolute paths: the server's PATH has no Homebrew or nvm entries.
local MKDIR = "/bin/mkdir"
local GIT = "/usr/bin/git"
local SLEEP = "/bin/sleep"

local MKDIR_TIMEOUT_S = 2
local GIT_TIMEOUT_S = 2
-- bridge_lock_test waits at most this long; well under the 30 s action limit.
local LOCK_TEST_MAX_S = 5

-- The keys bridge_key_probe binds (setup{ key_probe = true }), to check in the real
-- app that each press reaches the server. Key syntax: modifiers joined by "+", order
-- and case do not matter (Rex docs "Writing Keys"); rex keymap prints shift+cmd+l.
M.KEY_PROBE_KEYS = { "cmd+l", "cmd+u", "cmd+i", "shift+cmd+l" }

---@class RexBridgeKeyBind
---@field key string
---@field args { name: string, op: string }

-- The panel keys, bound only with setup{ keys = true }. Always action binds: 30 s
-- limit, nameable, callable from the CLI; function binds have 5 s. Key names checked
-- by pressing them in the real app (rev 31).
---@type RexBridgeKeyBind[]
M.PANEL_KEYS = {
  { key = "cmd+l", args = { name = "lazygit", op = "toggle" } },
  { key = "shift+cmd+l", args = { name = "lazygit", op = "flip" } },
  { key = "cmd+u", args = { name = "shell", op = "toggle" } },
  { key = "cmd+i", args = { name = "claude", op = "toggle" } },
}

---@class RexBridgeOpts
---@field keys? boolean          bind Cmd+L, Shift+Cmd+L, Cmd+U, Cmd+I to bridge_panel
---@field key_probe? boolean     tests only, needs test_actions: bind the same keys to
---                              bridge_key_probe
---@field test_actions? boolean  scratch-server tests only: bridge_probe, bridge_key_probe,
---                              bridge_lock_test, and the test-only bridge_panel args
---                              bin_dir and test_delay

---@type table<string, string>
local OPT_TYPES = { keys = "boolean", key_probe = "boolean", test_actions = "boolean" }

---@class RexBridgeCtx
---@field session_id? string
---@field block_id? string
---@field client_id? string
---@field origin? string
---@field server? string

---@class RexBridgeStep
---@field ok boolean
---@field error? string

-- Module state. It lives until the next `rex config reload` (fresh Lua state).
local run_count = 0
---@type table<string, integer>
local inflight = {}
local setup_done = false
---@type string|nil
local state_dir = nil
-- True once mkdir -p succeeded in this load. Reset when a file cannot be opened,
-- so a STATE dir deleted while the server runs is created again on the next write.
local state_dir_ready = false

-- ---------------------------------------------------------------------------
-- STATE dir and files (shared with the Neovim side)
-- ---------------------------------------------------------------------------

---STATE = $REX_BRIDGE_STATE or $HOME/.local/state/rex-nvim-bridge.
---REX_BRIDGE_STATE exists for tests on a scratch server; the real server never has it.
---@return string|nil dir
---@return string|nil err
function M.resolve_state_dir()
  local from_env = os.getenv("REX_BRIDGE_STATE")
  if from_env ~= nil and from_env ~= "" then
    return from_env, nil
  end
  local home = os.getenv("HOME")
  if home == nil or home == "" then
    return nil, "neither REX_BRIDGE_STATE nor HOME is set"
  end
  return home .. "/.local/state/rex-nvim-bridge", nil
end

---The STATE dir resolved by setup(), or nil before setup().
---@return string|nil
function M.state_dir()
  return state_dir
end

---Run a command through rex.exec and turn every failure into one error string.
---@param argv string[]
---@param timeout_s number
---@return table|nil result  the rex.exec result, only when r.ok
---@return string|nil err
local function exec_ok(argv, timeout_s)
  local r, err = rex.exec(argv, { timeout = timeout_s })
  if r == nil then
    return nil, ("%s did not run: %s"):format(argv[1], tostring(err))
  end
  if r.timed_out then
    return nil, ("%s timed out after %s s"):format(argv[1], tostring(timeout_s))
  end
  if not r.ok then
    return nil,
      ("%s failed (code %s, signal %s): %s"):format(argv[1], tostring(r.code), tostring(r.signal), tostring(r.stderr))
  end
  return r, nil
end
M.exec_ok = exec_ok

---The git toplevel of dir, or nil when dir is not in a work tree. A timeout or a git
---that did not run is logged; "not a git repository" (exit 128) is normal and is not.
---@param dir string
---@return string|nil
function M.git_toplevel(dir)
  local r, err = rex.exec({ GIT, "-C", dir, "rev-parse", "--show-toplevel" }, { timeout = GIT_TIMEOUT_S })
  if r == nil then
    M.log("warn", ("git rev-parse did not run in %s: %s"):format(dir, tostring(err)))
    return nil
  end
  if r.timed_out then
    M.log("warn", ("git rev-parse timed out after %d s in %s"):format(GIT_TIMEOUT_S, dir))
    return nil
  end
  if not r.ok then
    return nil
  end
  local top = tostring(r.stdout):gsub("%s+$", "")
  if top == "" then
    return nil
  end
  return top
end

---The repo dir, from this file's own path (.../rex/rex_bridge.lua).
---Gotcha: Rex's Lua gives the source as a bare path ("/…/rex/rex_bridge.lua", checked
---on rev 31); PUC Lua and LuaJIT prefix it with "@". Both are accepted.
---@return string|nil dir
---@return string|nil err  set when the path of this file cannot be read
function M.repo_dir()
  local info = debug.getinfo(1, "S")
  local source = info and info.source or ""
  local dir = source:match("^@?(/.*)/rex/rex_bridge%.lua$")
  if dir == nil then
    return nil,
      (
        "cannot find the rex-nvim-bridge directory: this file's source is %q, "
        .. "not an absolute path ending in /rex/rex_bridge.lua"
      ):format(tostring(source))
  end
  return dir, nil
end

---Create the STATE dir with /bin/mkdir -p (once per load while it keeps working).
---@return string|nil dir
---@return string|nil err
function M.ensure_state_dir()
  if state_dir == nil then
    return nil, "setup() has not run: no STATE dir"
  end
  if state_dir_ready then
    return state_dir, nil
  end
  -- -m 700 (owner-only, as the Neovim side creates it) applies to the last dir only,
  -- and only when mkdir creates it; an existing dir keeps its mode.
  local _, err = exec_ok({ MKDIR, "-p", "-m", "700", state_dir }, MKDIR_TIMEOUT_S)
  if err ~= nil then
    return nil, "cannot create STATE dir: " .. err
  end
  state_dir_ready = true
  return state_dir, nil
end

---Close a file handle and fold a close failure into one error string.
---@param fh file*
---@param path string
---@return boolean|nil ok
---@return string|nil err
local function close_file(fh, path)
  local closed, close_err = fh:close()
  if not closed then
    return nil, ("close %s: %s"):format(path, tostring(close_err))
  end
  return true, nil
end

---Write text to a file opened with mode ("w" or "a"). Every failure is returned.
---@param path string
---@param mode string
---@param text string
---@return boolean|nil ok
---@return string|nil err
local function write_file(path, mode, text)
  local fh, open_err = io.open(path, mode)
  if fh == nil then
    state_dir_ready = false
    return nil, ("open %s: %s"):format(path, tostring(open_err))
  end
  local written, write_err = fh:write(text)
  if not written then
    local _, close_err = close_file(fh, path)
    local msg = ("write %s: %s"):format(path, tostring(write_err))
    if close_err ~= nil then
      msg = msg .. "; " .. close_err
    end
    return nil, msg
  end
  return close_file(fh, path)
end

---Read a whole file.
---@param path string
---@return string|nil text
---@return string|nil err
function M.read_file(path)
  local fh, open_err = io.open(path, "r")
  if fh == nil then
    return nil, ("open %s: %s"):format(path, tostring(open_err))
  end
  local text = fh:read("*a") -- Lua 5.1 spelling
  local _, close_err = close_file(fh, path)
  if text == nil then
    return nil, ("read %s: no data"):format(path)
  end
  if close_err ~= nil then
    return nil, close_err
  end
  return text, nil
end

---Write a file atomically: PATH.tmp, then os.rename, so a reader never sees half a file.
---@param path string
---@param text string
---@return boolean|nil ok
---@return string|nil err
function M.write_file_atomic(path, text)
  local tmp = path .. ".tmp"
  local ok, err = write_file(tmp, "w", text)
  if not ok then
    return nil, err
  end
  local renamed, rename_err = os.rename(tmp, path)
  if not renamed then
    return nil, ("rename %s -> %s: %s"):format(tmp, path, tostring(rename_err))
  end
  return true, nil
end

---@return string  UTC time, e.g. 2026-12-07T19:48:43Z
local function utc_now()
  return os.date("!%Y-%m-%dT%H:%M:%SZ") --[[@as string]]
end

---Format one log line: "<UTC time> <LEVEL> <message>\n", newlines flattened.
---@param level string
---@param message string
---@return string
function M.format_log_line(level, message)
  local flat = tostring(message):gsub("[\r\n]+", " ")
  return ("%s %s %s\n"):format(utc_now(), tostring(level):upper(), flat)
end

---Append one line to STATE/rex.log. rex.log() does nothing in config Lua, so this
---is the module's only log. Failures go to the caller.
---@param level "debug"|"info"|"warn"|"error"
---@param message string
---@return string|nil path  the log file, on success
---@return string|nil err
function M.log(level, message)
  local dir, dir_err = M.ensure_state_dir()
  if dir == nil then
    return nil, dir_err
  end
  local path = dir .. "/rex.log"
  local ok, err = write_file(path, "a", M.format_log_line(level, message))
  if not ok then
    return nil, err
  end
  return path, nil
end

-- ---------------------------------------------------------------------------
-- One create at a time: two quick presses could otherwise create two panels
-- ---------------------------------------------------------------------------

---Take the inflight entry for key. Returns false, "busy" while an entry younger
---than LOCK_MAX_AGE_S exists. Every path of the caller must end with finish().
---Gotcha: os.time() counts whole seconds, so the compare is `<=`. With `<` an entry
---made at x.99 s would free after only ~9 s. With `<=` it frees after a real age
---of more than 10 s and at most 12 s, never earlier.
---Not wrapped in pcall anywhere: an error simply ends the action and the age rule
---frees the key.
---@param key string  e.g. window_id .. name for a panel
---@return boolean ok
---@return string|nil reason  "busy" when not ok
function M.begin(key)
  if type(key) ~= "string" or key == "" then
    error("inflight key must be a non-empty string, got " .. type(key), 2)
  end
  local now = os.time()
  local started = inflight[key]
  if started ~= nil and now - started <= M.LOCK_MAX_AGE_S then
    return false, "busy"
  end
  inflight[key] = now
  return true, nil
end

---Clear the inflight entry for key and return result unchanged, so a caller can
---write `return M.finish(key, { action = "created" })`.
---@generic T
---@param key string
---@param result T
---@return T
function M.finish(key, result)
  inflight[key] = nil
  return result
end

-- ---------------------------------------------------------------------------
-- Options
-- ---------------------------------------------------------------------------

---Validate setup() options. Raises on any problem: called at load time, where the
---snippet's pcall catches it.
---@param opts table|nil
---@return RexBridgeOpts
function M.validate_opts(opts)
  if opts == nil then
    return {}
  end
  if type(opts) ~= "table" then
    error("rex_bridge.setup: opts must be a table, got " .. type(opts), 0)
  end
  local problems = {}
  for key, value in pairs(opts) do
    local want = OPT_TYPES[key]
    if want == nil then
      table.insert(problems, ("unknown option %q"):format(tostring(key)))
    elseif type(value) ~= want then
      table.insert(problems, ("option %s: expected a %s, got %s"):format(key, want, type(value)))
    end
  end
  if #problems > 0 then
    table.sort(problems)
    error("rex_bridge.setup: " .. table.concat(problems, "; "), 0)
  end
  if opts.keys == true and opts.key_probe == true then
    -- Both bind the same four keys to different actions.
    error("rex_bridge.setup: keys and key_probe cannot both be on (they bind the same keys)", 0)
  end
  if opts.key_probe == true and opts.test_actions ~= true then
    -- bridge_key_probe exists only with test_actions; binds to a missing action fail.
    error("rex_bridge.setup: key_probe needs test_actions = true", 0)
  end
  return { keys = opts.keys == true, key_probe = opts.key_probe == true, test_actions = opts.test_actions == true }
end

-- ---------------------------------------------------------------------------
-- Actions
-- ---------------------------------------------------------------------------

---@param ctx RexBridgeCtx|nil
---@return string
local function describe_ctx(ctx)
  ctx = ctx or {}
  return ("block_id=%s origin=%s client_id=%s session_id=%s"):format(
    tostring(ctx.block_id),
    tostring(ctx.origin),
    tostring(ctx.client_id),
    tostring(ctx.session_id)
  )
end

---@return { ok: boolean, version: string, protocol: integer }
local function bridge_status()
  return { ok = true, version = M.VERSION, protocol = M.PROTOCOL }
end

---Probe step: write STATE/probe.json atomically and read it back.
---@param ctx RexBridgeCtx
---@param run integer
---@return table step
local function probe_file_step(ctx, run)
  local dir, dir_err = M.ensure_state_dir()
  if dir == nil then
    return { ok = false, error = dir_err }
  end
  local path = dir .. "/probe.json"
  local text, enc_err = rex.json.encode({ run = run, at = utc_now(), ctx = ctx })
  if text == nil then
    return { ok = false, path = path, error = "json encode: " .. tostring(enc_err) }
  end
  local written, write_err = M.write_file_atomic(path, text)
  if not written then
    return { ok = false, path = path, error = write_err }
  end
  local back, read_err = M.read_file(path)
  if back == nil then
    return { ok = false, path = path, error = read_err }
  end
  if back ~= text then
    return { ok = false, path = path, error = "read back differs from what was written" }
  end
  return { ok = true, path = path, bytes = #back }
end

---Probe step: /usr/bin/git --version through rex.exec with a small timeout.
---@return table step
local function probe_git_step()
  local r, err = exec_ok({ GIT, "--version" }, GIT_TIMEOUT_S)
  if r == nil then
    return { ok = false, error = err }
  end
  return { ok = true, output = (tostring(r.stdout):gsub("%s+$", "")) }
end

---Probe step: append a probe line to STATE/rex.log.
---@param ctx RexBridgeCtx
---@param run integer
---@return table step
local function probe_log_step(ctx, run)
  local path, err = M.log("info", ("probe run=%d %s"):format(run, describe_ctx(ctx)))
  if path == nil then
    return { ok = false, error = err }
  end
  return { ok = true, path = path }
end

---Test action: does the module work inside this server? Each step
---reports its own ok/error; a failing step does not hide the others.
---@param ctx RexBridgeCtx
---@return table
local function bridge_probe(ctx)
  run_count = run_count + 1
  local run = run_count
  local steps = {
    probe_file = probe_file_step(ctx, run),
    git = probe_git_step(),
  }
  -- Last, so the log line is written after the other steps ran.
  steps.log = probe_log_step(ctx, run)
  local all_ok = steps.probe_file.ok and steps.git.ok and steps.log.ok
  return {
    ok = all_ok,
    version = M.VERSION,
    ctx = ctx,
    run_count = run,
    lua_version = _VERSION,
    -- Bracket form on purpose: the module test bans the dotted spelling of this
    -- function anywhere in the code. Expected "nil" in config Lua.
    rex_sleep_type = type(rex["sleep"]),
    state_dir = state_dir,
    steps = steps,
  }
end

---Test action for key presses in the real app: log which key ran and with which ctx.
---@param ctx RexBridgeCtx
---@param args table
---@return table
local function bridge_key_probe(ctx, args)
  -- Required args are not enforced by Rex on rev 31 (see the gotchas above).
  if type(args.key) ~= "string" or args.key == "" then
    error("bridge_key_probe: key is required (a string)", 0)
  end
  local line = ("key=%s %s"):format(args.key, describe_ctx(ctx))
  local path, err = M.log("info", "key_probe " .. line)
  if path == nil then
    error("bridge_key_probe: " .. tostring(err), 0)
  end
  return { ok = true, key = args.key, ctx = ctx, line = line, log = path }
end

---Scratch-server test of the inflight lock: take the lock, wait
---with /bin/sleep through rex.exec, release. Deliberately no pcall: the test shows
---that a second call sees "busy" while the first waits.
---@param _ RexBridgeCtx
---@param args table
---@return table
local function bridge_lock_test(_, args)
  local seconds = args.seconds or 1
  if type(seconds) ~= "number" or seconds <= 0 or seconds > LOCK_TEST_MAX_S then
    error(("bridge_lock_test: seconds must be a number in (0, %d]"):format(LOCK_TEST_MAX_S), 0)
  end
  local key = "test"
  local ok = M.begin(key)
  if not ok then
    return { action = "busy" }
  end
  local _, err = exec_ok({ SLEEP, tostring(seconds) }, seconds + 2)
  if err ~= nil then
    M.finish(key, nil)
    error("bridge_lock_test: " .. err, 0)
  end
  return M.finish(key, { action = "created" })
end

---@class RexBridgeActionDef  one rex.action definition
---@field name string
---@field title string
---@field description string
---@field args table<string, string>
---@field run fun(ctx: RexBridgeCtx, args: table): table

---@class RexBridgeBindDef  one rex.bind call
---@field key string
---@field action string
---@field args table<string, string>

---The actions every load has, as shown in the palette. Builds the submodule objects,
---so a submodule that cannot load raises here.
---@param cfg RexBridgeOpts
---@return RexBridgeActionDef[]
local function user_action_defs(cfg)
  local panel = require("rex_bridge.panel").new(M, { test = cfg.test_actions == true })
  local focus = require("rex_bridge.focus").new(M)
  return {
    {
      name = "bridge_status",
      title = "Bridge: status",
      description = "Report that the rex-nvim-bridge module loaded, with its version and protocol.",
      args = {},
      run = bridge_status,
    },
    {
      name = "bridge_panel",
      title = "Bridge: panel",
      description = "Toggle, show, hide, ensure or flip a bridge panel (name=lazygit|claude|shell).",
      args = panel.args,
      run = panel.run,
    },
    {
      -- Never bound to a key: Neovim's <leader>aj calls it through rex do.
      name = "bridge_focus",
      title = "Bridge: focus a block",
      description = "Focus a block of this session (restores a hidden panel, switches tab). Arg: block=<block id>.",
      args = focus.args,
      run = focus.run,
    },
  }
end

---The scratch-server test actions (test_actions = true). They never show in a normal
---install.
---@param cfg RexBridgeOpts
---@return RexBridgeActionDef[]
local function test_action_defs(cfg)
  local defs = {
    {
      name = "bridge_probe",
      title = "Bridge: probe (tests)",
      description = "Tests only: check that files, rex.exec and module state work inside this server.",
      args = {},
      run = bridge_probe,
    },
    {
      name = "bridge_lock_test",
      title = "Bridge: lock test (tests)",
      description = "Tests only: hold the inflight lock while sleeping.",
      args = { seconds = "number?" },
      run = bridge_lock_test,
    },
  }
  if cfg.key_probe then
    table.insert(defs, {
      name = "bridge_key_probe",
      title = "Bridge: key probe (tests)",
      description = "Tests only: log the pressed key and the action ctx to STATE/rex.log.",
      args = { key = "string" },
      run = bridge_key_probe,
    })
  end
  return defs
end

---Every key bind of this load. Always action binds, never function binds: those have
---a 5 s limit and cannot be run from the CLI.
---@param cfg RexBridgeOpts
---@return RexBridgeBindDef[]
local function bind_defs(cfg)
  local binds = {}
  if cfg.keys then
    for _, bind in ipairs(M.PANEL_KEYS) do
      table.insert(
        binds,
        { key = bind.key, action = "bridge_panel", args = { name = bind.args.name, op = bind.args.op } }
      )
    end
  end
  if cfg.key_probe then
    for _, key in ipairs(M.KEY_PROBE_KEYS) do
      table.insert(binds, { key = key, action = "bridge_key_probe", args = { key = key } })
    end
  end
  return binds
end

---Raise unless def has what rex.action needs. Rex drops an action without a title
---and gives Lua no sign of it, so the check is done here.
---@param def RexBridgeActionDef
local function check_action_def(def)
  if type(def.name) ~= "string" or def.name == "" then
    error("rex_bridge.setup: an action has no name", 0)
  end
  if type(def.title) ~= "string" or def.title == "" then
    error(("rex_bridge.setup: action %s has no title"):format(def.name), 0)
  end
  if type(def.run) ~= "function" then
    error(("rex_bridge.setup: action %s has no run function"):format(def.name), 0)
  end
  if type(def.args) ~= "table" then
    error(("rex_bridge.setup: action %s has no args table"):format(def.name), 0)
  end
end

---All the actions of this load, checked.
---@param cfg RexBridgeOpts
---@return RexBridgeActionDef[]
local function all_action_defs(cfg)
  local defs = user_action_defs(cfg)
  if cfg.test_actions then
    for _, def in ipairs(test_action_defs(cfg)) do
      table.insert(defs, def)
    end
  end
  for _, def in ipairs(defs) do
    check_action_def(def)
  end
  return defs
end

---Define the bridge's actions (and binds). Runs at load time only: no API calls, no
---exec, no timers here. Raises on bad options or when a submodule cannot load; in
---both cases no action is defined yet, so the snippet's fallback bridge_status is the
---only one. A second call in the same load does nothing.
---@param opts RexBridgeOpts|nil
function M.setup(opts)
  if setup_done then
    return
  end
  local cfg = M.validate_opts(opts)
  local dir, dir_err = M.resolve_state_dir()
  if dir == nil then
    error("rex_bridge.setup: " .. tostring(dir_err), 0)
  end
  -- Build everything before the first rex.action call, so a failure above or here
  -- leaves Rex with none of this module's actions.
  local actions = all_action_defs(cfg)
  local binds = bind_defs(cfg)
  state_dir = dir
  for _, def in ipairs(actions) do
    rex.action(def)
  end
  for _, bind in ipairs(binds) do
    rex.bind(bind.key, bind.action, bind.args)
  end
  setup_done = true
end

return M
