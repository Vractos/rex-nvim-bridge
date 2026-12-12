-- rex_bridge/panel.lua: the bridge_panel action. The pure rules are in
-- rex_bridge/panel_rules.lua; this file makes the Rex calls.
--
-- Every gotcha at the top of rex/rex_bridge.lua applies here. The ones that matter
-- most in this file:
-- * Nothing that waits (rex.session.*, rex.block.call, rex.exec) is wrapped in a
--   protected call, and there is no loop that polls. Every rex.* call returns
--   nil, err on failure; each result is checked. (Lua 5.1 cannot yield across a
--   protected call: a wait inside one blocks every other Lua action and key bind.)
-- * The inflight lock (core.begin/core.finish) has no protected call around its
--   body either. An error between begin and finish ends the action and the lock's
--   10 s age frees the key, so a Lua bug never leaves it stuck. Code inside the lock
--   returns errors as values, so finish() runs first and the error is raised after it.
-- * Inside a config action rex.session.* calls default to the action's own session
--   (docs: customize/actions), so no session_id is passed. rex.block.call needs the
--   block_id inside its args table (checked against Rex API revision 31).
-- * No zoom code: the server keeps a tiled zoom behind floats, also after a float is
--   minimized or closed (checked against Rex API revision 31).
--
-- Module state per load (reset by `rex config reload`, which builds a fresh Lua
-- state): the layers this load created and when (the startup grace of the leftover
-- check, below).

local rules = require("rex_bridge.panel_rules")

local P = {}

-- A panel created by this load is not checked for leftovers for this long. Its
-- terminal shows the login shell until the shell runs the command (about 1.5 s for
-- Lazygit, 3.1 s for the interactive Claude panel), and a second Cmd+L in that time
-- must not close and recreate it.
P.STARTUP_GRACE_S = 10

-- What set_layer_state returns in Lua when the floating layer holds the window's last
-- visible panes, i.e. hiding it would leave nothing on screen (checked against Rex
-- API revision 31). The Lua error string has no "code=bad_request" part; the CLI
-- adds that.
local LAST_VISIBLE_MARKER = "last visible panes"
P.NOTHING_BEHIND = "Nothing behind this panel. Open Neovim or a shell first."

-- Scratch-server tests only: the longest test_delay accepted (well under 30 s).
local TEST_DELAY_MAX_S = 5
local SLEEP = "/bin/sleep"

---@class RexBridgePanelCore  the parts of rex_bridge.lua this file uses
---@field begin fun(key: string): boolean, string|nil
---@field finish fun(key: string, result: any): any
---@field log fun(level: string, message: string): string|nil, string|nil
---@field exec_ok fun(argv: string[], timeout_s: number): table|nil, string|nil
---@field git_toplevel fun(dir: string): string|nil
---@field write_file_atomic fun(path: string, text: string): boolean|nil, string|nil
---@field ensure_state_dir fun(): string|nil, string|nil
---@field state_dir fun(): string|nil
---@field repo_dir fun(): string|nil, string|nil

---@class RexBridgePanel
---@field core RexBridgePanelCore
---@field test boolean                      test_actions on: bin_dir and test_delay accepted
---@field created_at table<string, integer> layer_id -> os.time() of create, this load

---@class RexBridgePanelArgs
---@field name string
---@field op string
---@field cwd? string
---@field bin_dir? string     test only
---@field test_delay? number  test only

---@class RexBridgePanelResult
---@field action string
---@field name string
---@field op string
---@field layer_id? string
---@field block_id? string
---@field state? string
---@field mode? string
---@field cwd? string
---@field created? boolean
---@field replaced? boolean
---@field reason? string

---Log the message to STATE/rex.log, then fail the action with it. The caller (rex do,
---a key press) gets the message; the log keeps it for key presses, whose errors the
---app may not show.
---@param self RexBridgePanel
---@param msg string
local function fail(self, msg)
  local _, log_err = self.core.log("error", "bridge_panel: " .. msg)
  if log_err ~= nil then
    msg = msg .. " (also failed to log it: " .. log_err .. ")"
  end
  error(msg, 0)
end

---Log a warning to STATE/rex.log. A warning never fails the action. If the log write
---fails too, there is nowhere else to report it (rex.log does nothing inside a config
---action), so that second failure is dropped on purpose.
---@param self RexBridgePanel
---@param msg string
local function warn(self, msg)
  local _, _ = self.core.log("warn", "bridge_panel: " .. msg)
end

-- ---------------------------------------------------------------------------
-- Arguments
-- ---------------------------------------------------------------------------

---The args table for rex.action. Declared args are typed, and an undeclared arg fails,
---so without test_actions Rex itself rejects bin_dir and test_delay.
---@param test boolean
---@return table<string, string>
function P.declared_args(test)
  local args = { name = "string", op = "string", cwd = "string?" }
  if test then
    args.bin_dir = "string?"
    args.test_delay = "number?"
  end
  return args
end

---Check the args (Rex does not enforce required args on rev 31; see rex_bridge.lua).
---@param self RexBridgePanel
---@param args RexBridgePanelArgs
---@return string|nil err
local function check_args(self, args)
  local err = rules.check_args(args.name, args.op)
  if err ~= nil then
    return err
  end
  if args.cwd ~= nil and type(args.cwd) ~= "string" then
    return "cwd must be a string"
  end
  if not self.test and (args.bin_dir ~= nil or args.test_delay ~= nil) then
    return "bin_dir and test_delay are for scratch-server tests only (setup test_actions)"
  end
  if args.bin_dir ~= nil and (type(args.bin_dir) ~= "string" or args.bin_dir:sub(1, 1) ~= "/") then
    return "bin_dir must be an absolute path"
  end
  if args.test_delay ~= nil then
    local d = args.test_delay
    if type(d) ~= "number" or d <= 0 or d > TEST_DELAY_MAX_S then
      return ("test_delay must be a number in (0, %d]"):format(TEST_DELAY_MAX_S)
    end
  end
  return nil
end

-- ---------------------------------------------------------------------------
-- Reading the session
-- ---------------------------------------------------------------------------

---@param self RexBridgePanel
---@return table view
local function read_view(self)
  local view, err = rex.session.view({})
  if view == nil then
    fail(self, "session.view failed: " .. tostring(err))
  end
  return view
end

---@param view table
---@param window_id string
---@return table|nil
local function window_by_id(view, window_id)
  for _, window in ipairs(view.windows or {}) do
    if window.window_id == window_id then
      return window
    end
  end
  return nil
end

---The terminal process reply of a block, or nil and an error.
---@param block_id string
---@return table|nil process
---@return string|nil err
local function read_process(block_id)
  local process, err = rex.block.call(rules.TERMINAL_CREATOR, "process", { block_id = block_id })
  if process == nil then
    return nil, ("process of %s: %s"):format(block_id, tostring(err))
  end
  return process, nil
end

-- ---------------------------------------------------------------------------
-- Lazygit mode in STATE/rex-state.json (survives `rex config reload`)
-- ---------------------------------------------------------------------------

---@param self RexBridgePanel
---@return string|nil path
local function state_file(self)
  local dir = self.core.state_dir()
  if dir == nil then
    return nil
  end
  return dir .. "/rex-state.json"
end

---Read and decode rex-state.json. A missing file is not an error (nil, nil).
---@param self RexBridgePanel
---@return table|nil decoded
---@return string|nil err
local function read_state(self)
  local path = state_file(self)
  if path == nil then
    return nil, "setup() has not run: no STATE dir"
  end
  -- Gotcha: io.open failing is read as "no file yet". An unreadable file then also
  -- gives the default mode, and flip replaces it (save_mode).
  local fh = io.open(path, "r")
  if fh == nil then
    return nil, nil
  end
  local text = fh:read("*a") -- Lua 5.1 spelling: Rex config Lua is 5.1
  fh:close()
  if text == nil or text == "" then
    return nil, ("%s is empty"):format(path)
  end
  local decoded, decode_err = rex.json.decode(text)
  if decoded == nil then
    return nil, ("%s: %s"):format(path, tostring(decode_err))
  end
  return decoded, nil
end

---The saved Lazygit mode, default "float". Problems are logged, never fatal: a bad
---state file must not stop Cmd+L.
---@param self RexBridgePanel
---@return string mode
local function load_mode(self)
  local decoded, err = read_state(self)
  if err ~= nil then
    warn(self, "using the default lazygit_mode: " .. err)
    return rules.DEFAULT_MODE
  end
  local mode, problem = rules.mode_from_state(decoded)
  if problem ~= nil then
    warn(self, "using the default lazygit_mode: " .. problem)
  end
  return mode
end

---Save the Lazygit mode atomically (.tmp + rename), keeping other keys.
---@param self RexBridgePanel
---@param mode string
---@return boolean|nil ok
---@return string|nil err
local function save_mode(self, mode)
  local dir, dir_err = self.core.ensure_state_dir()
  if dir == nil then
    return nil, dir_err
  end
  local decoded, read_err = read_state(self)
  if read_err ~= nil or type(decoded) ~= "table" then
    decoded = {} -- an unreadable file is replaced, not merged
  end
  decoded.lazygit_mode = mode
  local text, enc_err = rex.json.encode(decoded)
  if text == nil then
    return nil, "json encode: " .. tostring(enc_err)
  end
  return self.core.write_file_atomic(dir .. "/rex-state.json", text)
end

-- ---------------------------------------------------------------------------
-- Create: cwd and command
-- ---------------------------------------------------------------------------

---Create cwd, in order: explicit cwd; else the cwd block's foreground cwd; then its
---git toplevel; else that cwd; else $HOME.
---@param self RexBridgePanel
---@param window table
---@param ctx RexBridgeCtx
---@param explicit string|nil
---@return string
local function create_cwd(self, window, ctx, explicit)
  local base = nil
  if explicit ~= nil and explicit ~= "" then
    base = explicit
  else
    local block_id = rules.cwd_block(window, ctx.block_id)
    if block_id ~= nil then
      local process, err = read_process(block_id)
      if process == nil then
        warn(self, "cannot read the focused block's cwd: " .. err)
      elseif type(process.foreground) == "table" and type(process.foreground.cwd) == "string" then
        base = process.foreground.cwd
      end
    end
  end
  if base == nil or base == "" then
    return os.getenv("HOME") or "/"
  end
  return self.core.git_toplevel(base) or base
end

---True when path can be opened for reading.
---@param path string
---@return boolean
local function file_exists(path)
  local fh = io.open(path, "r")
  if fh == nil then
    return false
  end
  fh:close()
  return true
end

---The --use-config-file value for Lazygit: the user's config files (found like
---Lazygit finds them, see panel_rules.lazygit_user_configs), then bridge.yml.
---@param self RexBridgePanel
---@return string|nil files
---@return string|nil err
local function lazygit_config_files(self)
  local repo, repo_err = self.core.repo_dir()
  if repo == nil then
    return nil, "cannot find lazygit/bridge.yml: " .. tostring(repo_err)
  end
  local user_configs = rules.lazygit_user_configs(os.getenv, file_exists)
  return rules.lazygit_config_files(user_configs, repo .. "/lazygit/bridge.yml"), nil
end

---@param self RexBridgePanel
---@param name string
---@param bin_dir string|nil
---@return string[]|nil command  nil for the shell drawer (and on error)
---@return string|nil err
local function panel_command(self, name, bin_dir)
  local files = ""
  if name == "lazygit" then
    local found, err = lazygit_config_files(self)
    if found == nil then
      return nil, err
    end
    files = found
  end
  return rules.command(name, files, bin_dir), nil
end

-- ---------------------------------------------------------------------------
-- Steps on a found panel
-- ---------------------------------------------------------------------------

---normal + raise + focus, in one revision.
---@param layer_id string
---@return string|nil err
local function show_layer(layer_id)
  local r, err = rex.session.set_layer_state({ layer_id = layer_id, state = "normal", focus = true })
  if r == nil then
    return "set_layer_state normal failed: " .. tostring(err)
  end
  return nil
end

---@param layer_id string
---@return string|nil err
local function minimize_layer(layer_id)
  local r, err = rex.session.set_layer_state({ layer_id = layer_id, state = "minimized" })
  if r == nil then
    if tostring(err):find(LAST_VISIBLE_MARKER, 1, true) then
      return P.NOTHING_BEHIND
    end
    return "set_layer_state minimized failed: " .. tostring(err)
  end
  return nil
end

---@param block_id string
---@return string|nil err
local function focus_block(block_id)
  local r, err = rex.session.focus_block({ block_id = block_id })
  if r == nil then
    return "focus_block failed: " .. tostring(err)
  end
  return nil
end

---@param layer_id string
---@param bounds number[]
---@return string|nil err
local function resize_layer(layer_id, bounds)
  local r, err = rex.session.resize_layer({ layer_id = layer_id, bounds = bounds })
  if r == nil then
    return "resize_layer failed: " .. tostring(err)
  end
  return nil
end

---Run one step on a found panel. Returns an error message or nil.
---@param step RexBridgePanelStep
---@param found RexBridgeFoundPanel
---@param mode string|nil
---@return string|nil err
local function run_step(step, found, mode)
  if step == "show" or step == "raise" then
    return show_layer(found.layer_id)
  end
  if step == "minimize" then
    return minimize_layer(found.layer_id)
  end
  if step == "focus_block" then
    return focus_block(found.block_id)
  end
  if step == "resize" or step == "resize_show" then
    local err = resize_layer(found.layer_id, rules.bounds("lazygit", mode))
    if err ~= nil or step == "resize" then
      return err
    end
    return show_layer(found.layer_id)
  end
  if step == "report" or step == "nothing" then
    return nil
  end
  return "internal error: no handler for step " .. tostring(step)
end

---@param args RexBridgePanelArgs
---@param action string
---@param found RexBridgeFoundPanel|nil
---@param mode string|nil
---@return RexBridgePanelResult
local function result(args, action, found, mode)
  return {
    action = action,
    name = args.name,
    op = args.op,
    layer_id = found and found.layer_id or nil,
    block_id = found and found.block_id or nil,
    mode = mode,
  }
end

---Use a panel found on the re-read inside the lock: another run created it meanwhile
---(two quick key presses), or the leftover's layer now holds other panes too.
---@param args RexBridgePanelArgs
---@param found RexBridgeFoundPanel
---@param mode string|nil
---@param reason string|nil
---@return RexBridgePanelResult|nil
---@return string|nil err
local function use_existing(args, found, mode, reason)
  local out
  if args.op == "ensure" then
    out = result(args, "exists", found, mode)
  else
    local err
    if found.kind == "tiled" then
      err = focus_block(found.block_id)
    else
      err = show_layer(found.layer_id)
    end
    if err ~= nil then
      return nil, err
    end
    out = result(args, "focused", found, mode)
  end
  out.reason = reason
  return out, nil
end

---Why a leftover panel is kept although it is a leftover: its layer holds other panes,
---and closing the layer would end them.
---@param args RexBridgePanelArgs
---@param found RexBridgeFoundPanel
---@return string
local function shared_layer_reason(args, found)
  return (
    "the %s panel does not run %s, but its layer holds %d other pane(s); it was not "
    .. "replaced, because closing the layer would end them. Close it yourself."
  ):format(args.name, args.name, found.block_count - 1)
end

-- ---------------------------------------------------------------------------
-- Create, under the inflight lock (two concurrent new_layer calls make two layers)
-- ---------------------------------------------------------------------------

---@class RexBridgeCreatePlan
---@field args RexBridgePanelArgs
---@field window_id string
---@field mode string|nil
---@field focus boolean
---@field cwd string
---@field replace_layer string|nil  the leftover layer to close after the new panel is made
---@field save_mode boolean         flip: save mode just before new_layer (inside the lock)

---The mode a result reports when this run did not create the panel: for flip that is
---the saved mode (the flipped one was never saved), else the mode of the plan.
---@param self RexBridgePanel
---@param plan { mode: string|nil, save_mode: boolean }
---@return string|nil
local function reported_mode(self, plan)
  if plan.save_mode then
    return load_mode(self)
  end
  return plan.mode
end

---Record that this load created layer_id at time now (for the startup grace below),
---and forget entries older than STARTUP_GRACE_S: they are never read again, so the
---table holds only the panels made in the last few seconds.
---@param created_at table<string, integer>  layer_id -> os.time() of create
---@param layer_id string
---@param now integer
function P.remember_created(created_at, layer_id, now)
  for id, at in pairs(created_at) do
    if now - at > P.STARTUP_GRACE_S then
      created_at[id] = nil -- clearing a field during pairs() is allowed in Lua
    end
  end
  created_at[layer_id] = now
end

---Close the leftover layer, AFTER the new panel exists. Gotcha (seen on Rex API
---revision 31): closing the FOCUSED float hands focus back along the focus history,
---and when that block sits in a minimized float Rex restores that float. Made first
---with focus, the new panel holds focus and the leftover is closed unfocused. With
---op=ensure (no focus) a focused leftover can still hand focus back; accepted, it is
---the rare case of Start Claude while a leftover Claude pane has focus.
---@param replace_layer string
---@param new_layer_id string
---@return string|nil err
local function close_leftover(replace_layer, new_layer_id)
  local closed, close_err = rex.session.close_layer({ layer_id = replace_layer })
  if closed == nil then
    return ("the new panel is layer %s, but close_layer of the leftover layer %s failed: %s"):format(
      new_layer_id,
      replace_layer,
      tostring(close_err)
    )
  end
  return nil
end

---Re-read the view inside the lock (another run may have made the panel meanwhile)
---and decide: true when the panel must be created, else false and the result of
---using what is there now.
---@param self RexBridgePanel
---@param plan RexBridgeCreatePlan
---@return boolean create
---@return RexBridgePanelResult|nil
---@return string|nil err
local function recheck_locked(self, plan)
  local args = plan.args
  local view, view_err = rex.session.view({})
  if view == nil then
    return false, nil, "session.view failed: " .. tostring(view_err)
  end
  local window = window_by_id(view, plan.window_id)
  if window == nil then
    return false, nil, ("window %s closed before the panel was created"):format(plan.window_id)
  end
  local now_found = rules.find_panel(window, rules.PANELS[args.name].label)
  if now_found == nil then
    return true, nil, nil
  end
  if plan.replace_layer == nil or now_found.layer_id ~= plan.replace_layer then
    local out, err = use_existing(args, now_found, reported_mode(self, plan), nil)
    return false, out, err
  end
  -- The leftover is still there. Check its block count again on the fresh view: the
  -- user may have split it since the first read.
  if not rules.layer_is_panel_only(now_found) then
    local reason = shared_layer_reason(args, now_found)
    warn(self, reason)
    local out, err = use_existing(args, now_found, reported_mode(self, plan), reason)
    return false, out, err
  end
  return true, nil, nil
end

---Create the panel (and replace a leftover). Runs inside the lock; returns errors as
---values so the caller can finish() first.
---@param self RexBridgePanel
---@param plan RexBridgeCreatePlan
---@return RexBridgePanelResult|nil
---@return string|nil err
local function create_locked(self, plan)
  local args = plan.args
  if args.test_delay ~= nil then
    local _, err = self.core.exec_ok({ SLEEP, tostring(args.test_delay) }, args.test_delay + 2)
    if err ~= nil then
      return nil, "test_delay: " .. err
    end
  end
  local must_create, existing, check_err = recheck_locked(self, plan)
  if not must_create then
    return existing, check_err
  end
  -- Before the mode is saved: a flip that cannot build its command changes nothing.
  local command, command_err = panel_command(self, args.name, args.bin_dir)
  if command_err ~= nil then
    return nil, command_err
  end
  -- flip saves its mode only here, when this run really creates the panel: a busy or
  -- use-existing run must not change the saved mode under a panel another run made.
  if plan.save_mode then
    local ok, save_err = save_mode(self, plan.mode)
    if not ok then
      return nil, "cannot save lazygit_mode: " .. tostring(save_err)
    end
  end
  local layer_args = rules.new_layer_args({
    name = args.name,
    window_id = plan.window_id,
    bounds = rules.bounds(args.name, plan.mode),
    focus = plan.focus,
    cwd = plan.cwd,
    command = command,
  })
  local created, new_err = rex.session.new_layer(layer_args)
  if created == nil then
    return nil, "new_layer failed: " .. tostring(new_err)
  end
  if type(created.layer_id) ~= "string" or type(created.block_ids) ~= "table" then
    return nil, "new_layer returned no layer_id or block_ids"
  end
  P.remember_created(self.created_at, created.layer_id, os.time())
  local out = result(args, args.op == "flip" and "flipped" or "created", {
    layer_id = created.layer_id,
    block_id = created.block_ids[1],
    kind = "floating",
    block_count = 1,
  }, plan.mode)
  out.created = true
  out.replaced = false
  out.cwd = plan.cwd
  if plan.replace_layer ~= nil then
    -- The new panel exists and works, so a failed close is not an error: the action
    -- reports the panel it made, and the leftover stays for the user to close.
    local close_err = close_leftover(plan.replace_layer, created.layer_id)
    if close_err ~= nil then
      warn(self, close_err)
      out.reason = close_err
      return out, nil
    end
    out.replaced = true
  end
  return out, nil
end

---@class RexBridgeCreateRequest
---@field mode string|nil
---@field focus boolean
---@field replace_layer string|nil
---@field save_mode boolean

---Create a panel: work out the cwd (the git exec) first, then take the lock, so the
---lock is held only for the create itself.
---@param self RexBridgePanel
---@param ctx RexBridgeCtx
---@param window table
---@param args RexBridgePanelArgs
---@param req RexBridgeCreateRequest
---@return RexBridgePanelResult
local function create(self, ctx, window, args, req)
  local cwd = create_cwd(self, window, ctx, args.cwd)
  local key = window.window_id .. args.name
  local ok = self.core.begin(key)
  if not ok then
    return result(args, "busy", nil, reported_mode(self, req))
  end
  local out, err = create_locked(self, {
    args = args,
    window_id = window.window_id,
    mode = req.mode,
    focus = req.focus,
    cwd = cwd,
    replace_layer = req.replace_layer,
    save_mode = req.save_mode,
  })
  self.core.finish(key, nil)
  if err ~= nil then
    fail(self, err)
  end
  return out
end

-- ---------------------------------------------------------------------------
-- The action
-- ---------------------------------------------------------------------------

---@param self RexBridgePanel
---@param layer_id string
---@return boolean
local function in_startup_grace(self, layer_id)
  local at = self.created_at[layer_id]
  return at ~= nil and os.time() - at <= P.STARTUP_GRACE_S
end

---Is the found panel a leftover? A terminal whose program ended always is: its pane
---stays with the output, and process returns only last_exit (checked against Rex API
---revision 31 with a command that exited 1). Otherwise a panel this
---load created within STARTUP_GRACE_S is trusted, and the foreground decides. A process
---that cannot be read for another reason keeps the panel; the problem is logged.
---@param self RexBridgePanel
---@param args RexBridgePanelArgs
---@param step RexBridgePanelStep
---@param found RexBridgeFoundPanel|nil
---@return boolean
local function is_leftover(self, args, step, found)
  if not rules.needs_leftover_check(args.name, args.op, step, found) then
    return false
  end
  ---@cast found RexBridgeFoundPanel
  local process, err = read_process(found.block_id)
  if process == nil then
    warn(self, "leftover check skipped: " .. tostring(err))
    return false
  end
  if rules.has_ended(process) then
    return true
  end
  if in_startup_grace(self, found.layer_id) then
    return false
  end
  return rules.is_leftover(args.name, process)
end

---What to do about leftovers: "keep" (not a leftover), "replace", or "shared" (a
---leftover whose layer holds other panes: kept, because close_layer would end them;
---the reason is logged).
---@param self RexBridgePanel
---@param args RexBridgePanelArgs
---@param step RexBridgePanelStep
---@param found RexBridgeFoundPanel|nil
---@return "keep"|"replace"|"shared"
---@return string|nil reason  set for "shared"
local function leftover_status(self, args, step, found)
  if not is_leftover(self, args, step, found) then
    return "keep", nil
  end
  ---@cast found RexBridgeFoundPanel
  if not rules.layer_is_panel_only(found) then
    local reason = shared_layer_reason(args, found)
    warn(self, reason)
    return "shared", reason
  end
  return "replace", nil
end

---Save the flipped Lazygit mode before resizing a found panel.
---@param self RexBridgePanel
---@param mode string
local function save_flipped_mode(self, mode)
  local ok, err = save_mode(self, mode)
  if not ok then
    fail(self, "cannot save lazygit_mode: " .. tostring(err))
  end
end

---bridge_panel name=lazygit|claude|shell op=toggle|show|hide|ensure|flip [cwd=DIR]
---@param self RexBridgePanel
---@param ctx RexBridgeCtx
---@param args RexBridgePanelArgs
---@return RexBridgePanelResult
local function run(self, ctx, args)
  ctx = ctx or {}
  local arg_err = check_args(self, args)
  if arg_err ~= nil then
    fail(self, arg_err)
  end
  local view = read_view(self)
  local window = rules.target_window(view, ctx.block_id)
  if window == nil then
    fail(self, "no window to put the panel in (the session has no active window)")
  end
  local found = rules.find_panel(window, rules.PANELS[args.name].label)
  local state = rules.panel_state(window, found)
  local step = rules.decide(args.op, state)
  -- The mode is read on every Lazygit run (create and flip use it).
  local mode = nil
  if args.name == "lazygit" then
    mode = load_mode(self)
  end
  local flipping = args.op == "flip" and step ~= "nothing"
  if flipping then
    mode = rules.other_mode(mode or rules.DEFAULT_MODE)
  end
  local status, reason = leftover_status(self, args, step, found)
  if status == "replace" then
    ---@cast found RexBridgeFoundPanel
    return create(self, ctx, window, args, {
      mode = mode,
      focus = rules.replace_step(args.op) == "create",
      replace_layer = found.layer_id,
      save_mode = flipping,
    })
  end
  if step == "create" or step == "create_quiet" then
    return create(self, ctx, window, args, { mode = mode, focus = step == "create", save_mode = flipping })
  end
  if flipping then
    save_flipped_mode(self, mode)
  end
  local err = run_step(step, found --[[@as RexBridgeFoundPanel]], mode)
  if err ~= nil then
    fail(self, err)
  end
  local out = result(args, rules.STEP_ACTION[step], found, mode)
  out.state = state
  out.reason = reason
  if step == "nothing" and state == "docked_focused" then
    out.reason = "the docked panel has focus; going back to Neovim from it is not available yet"
  end
  return out
end

---A bridge_panel instance for one load. Its state (created_at) lives until the next
---`rex config reload`.
---@param core RexBridgePanelCore
---@param opts { test: boolean }
---@return { run: fun(ctx: RexBridgeCtx, args: RexBridgePanelArgs): RexBridgePanelResult, args: table<string, string> }
function P.new(core, opts)
  ---@type RexBridgePanel
  local self = { core = core, test = opts.test == true, created_at = {} }
  return {
    args = P.declared_args(self.test),
    run = function(ctx, args)
      return run(self, ctx, args)
    end,
  }
end

return P
