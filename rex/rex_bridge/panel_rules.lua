-- rex_bridge/panel_rules.lua: the pure rules of bridge_panel.
--
-- No rex.* calls and no IO here: every function takes plain tables (a session.view
-- reply, a terminal process reply) and returns plain values, so the decision logic
-- can be tested with no server (tests/rex_module_spec.lua). The effects live in
-- rex_bridge/panel.lua.

local R = {}

R.TERMINAL_CREATOR = "com.superlogical.terminal"
R.SHELL_FLAVOR = "com.superlogical.terminal.shell"

-- Lazygit modes. The mode is read from STATE/rex-state.json, never inferred from
-- bounds, so a float the user dragged elsewhere keeps its mode.
R.DEFAULT_MODE = "float"
---@type table<string, boolean>
R.MODES = { float = true, side = true }

---@class RexBridgePanelSpec
---@field label string                 lookup key in session.view
---@field bounds? number[]             fixed [x,y,w,h]; nil when bounds depend on the mode
---@field mode_bounds? table<string, number[]>
---@field interactive boolean
---@field env table<string, string>

-- Labels are constants shared with the Neovim side; they are how a panel is found
-- again (a label set in new_layer survives OSC 0/2 title changes). A new terminal
-- block's default label is "shell", so the drawer uses "shell drawer".
---@type table<string, RexBridgePanelSpec>
R.PANELS = {
  lazygit = {
    label = "lazygit",
    mode_bounds = {
      float = { 0.075, 0.06, 0.85, 0.88 },
      side = { 0.55, 0, 0.45, 1 },
    },
    -- Default login shell, not interactive: Lazygit needs the login PATH (nvm node
    -- for git hooks), not .zshrc. Do not use shell = "none" here: the PATH then lacks
    -- nvm node and git hooks that need node fail.
    interactive = false,
    env = { REX_BRIDGE_PANEL = "lazygit" },
  },
  claude = {
    label = "claude",
    bounds = { 0.52, 0.05, 0.45, 0.88 },
    -- interactive reads ~/.zshrc (bun, pnpm on PATH); DISABLE_AUTO_UPDATE stops
    -- oh-my-zsh's update prompt, which otherwise stops the panel before claude runs.
    interactive = true,
    env = { REX_BRIDGE_PANEL = "claude", DISABLE_AUTO_UPDATE = "true" },
  },
  shell = {
    label = "shell drawer",
    bounds = { 0, 0.6, 1, 0.4 },
    interactive = false,
    env = { REX_BRIDGE_PANEL = "shell" },
  },
}

---@type table<string, boolean>
R.OPS = { toggle = true, show = true, hide = true, ensure = true, flip = true }

-- Panel states. "focused" and "visible" are normal floating layers; "docked" panels
-- sit in the tiled layer (Alt+Cmd+Enter in the app).
---@alias RexBridgePanelState "missing"|"minimized"|"focused"|"visible"|"docked"|"docked_focused"

-- Steps (what to do):
--   create        new_layer with focus          create_quiet  new_layer without focus
--   show          normal + focus (was minimized) raise        normal + focus (was visible)
--   minimize      minimized                      focus_block   focus_block (docked panel)
--   resize        resize_layer (flip)            resize_show   resize_layer + normal + focus
--   report        nothing to change (ensure)     nothing       nothing to change
---@alias RexBridgePanelStep "create"|"create_quiet"|"show"|"raise"|"minimize"|"focus_block"|"resize"|"resize_show"|"report"|"nothing"

-- What each op does in each state. Flip on a docked panel does nothing (the mode is
-- not changed either). Toggle on a focused docked panel should go "back to Neovim";
-- for now it does nothing.
-- TODO(roadmap): a "back to Neovim" action will replace this "nothing".
---@type table<string, table<RexBridgePanelState, RexBridgePanelStep>>
R.TABLE = {
  toggle = {
    missing = "create",
    minimized = "show",
    focused = "minimize",
    visible = "raise",
    docked = "focus_block",
    docked_focused = "nothing",
  },
  show = {
    missing = "create",
    minimized = "show",
    focused = "raise",
    visible = "raise",
    docked = "focus_block",
    docked_focused = "focus_block",
  },
  hide = {
    missing = "nothing",
    minimized = "nothing",
    focused = "minimize",
    visible = "minimize",
    docked = "nothing",
    docked_focused = "nothing",
  },
  ensure = {
    missing = "create_quiet",
    minimized = "report",
    focused = "report",
    visible = "report",
    docked = "report",
    docked_focused = "report",
  },
  flip = {
    missing = "create",
    minimized = "resize_show",
    focused = "resize",
    visible = "resize",
    docked = "nothing",
    docked_focused = "nothing",
  },
}

-- The "action" field of the result for each step that changes or reports something.
---@type table<RexBridgePanelStep, string>
R.STEP_ACTION = {
  create = "created",
  create_quiet = "created",
  show = "shown",
  raise = "focused",
  minimize = "hidden",
  focus_block = "focused",
  resize = "flipped",
  resize_show = "flipped",
  report = "exists",
  nothing = "nothing",
}

-- Process names that count as a plain shell (for the leftover check). On
-- macOS a login shell runs under `login`.
---@type table<string, boolean>
R.SHELL_NAMES = {
  zsh = true,
  bash = true,
  sh = true,
  fish = true,
  dash = true,
  ksh = true,
  tcsh = true,
  csh = true,
  login = true,
}

---@param op string
---@param state RexBridgePanelState
---@return RexBridgePanelStep
function R.decide(op, state)
  local row = R.TABLE[op]
  if row == nil then
    error("panel_rules.decide: unknown op " .. tostring(op), 2)
  end
  local step = row[state]
  if step == nil then
    error("panel_rules.decide: unknown state " .. tostring(state), 2)
  end
  return step
end

---Validate bridge_panel's name and op. Returns an error message or nil.
---@param name unknown
---@param op unknown
---@return string|nil err
function R.check_args(name, op)
  if type(name) ~= "string" or R.PANELS[name] == nil then
    return ("name must be lazygit, claude or shell, got %s"):format(tostring(name))
  end
  if type(op) ~= "string" or not R.OPS[op] then
    return ("op must be toggle, show, hide, ensure or flip, got %s"):format(tostring(op))
  end
  if op == "flip" and name ~= "lazygit" then
    return "op=flip works only for name=lazygit (float <-> side)"
  end
  return nil
end

---@param mode string
---@return string
function R.other_mode(mode)
  if mode == "side" then
    return "float"
  end
  return "side"
end

---Bounds for a panel. Lazygit's depend on the mode.
---@param name string
---@param mode string|nil
---@return number[]
function R.bounds(name, mode)
  local spec = R.PANELS[name]
  if spec.mode_bounds ~= nil then
    return spec.mode_bounds[mode or R.DEFAULT_MODE] or spec.mode_bounds[R.DEFAULT_MODE]
  end
  return spec.bounds
end

---The mode stored in a decoded rex-state.json table, or the default.
---@param decoded table|nil
---@return string mode
---@return string|nil problem  set when the stored value was unusable
function R.mode_from_state(decoded)
  if decoded == nil then
    return R.DEFAULT_MODE, nil
  end
  if type(decoded) ~= "table" then
    return R.DEFAULT_MODE, "rex-state.json is not a JSON object"
  end
  local mode = decoded.lazygit_mode
  if mode == nil then
    return R.DEFAULT_MODE, nil
  end
  if not R.MODES[mode] then
    return R.DEFAULT_MODE, ("unknown lazygit_mode %s"):format(tostring(mode))
  end
  return mode, nil
end

---@param window table  a session.view window
---@param block_id string
---@return boolean
local function window_has_block(window, block_id)
  for _, layer in ipairs(window.layers or {}) do
    for _, block in ipairs(layer.blocks or {}) do
      if block.block_id == block_id then
        return true
      end
    end
  end
  return false
end

---The target window: the one holding block_id, else the active window.
---@param view table  session.view reply
---@param block_id string|nil
---@return table|nil window
function R.target_window(view, block_id)
  local windows = view.windows or {}
  if type(block_id) == "string" and block_id ~= "" then
    for _, window in ipairs(windows) do
      if window_has_block(window, block_id) then
        return window
      end
    end
  end
  for _, window in ipairs(windows) do
    if window.window_id == view.active_window_id then
      return window
    end
  end
  return nil
end

---@class RexBridgeFoundPanel
---@field layer_id string
---@field block_id string
---@field kind string          "tiled" or "floating" (unknown kinds count as floating)
---@field state string|nil     "minimized" or nil (normal)
---@field block_count integer  how many blocks the panel's layer holds (1 for a panel bridge_panel made)

---The panel with this label in ANY layer of the window, floating or tiled: a docked
---panel (Alt+Cmd+Enter in the app) must be found, never duplicated.
---@param window table
---@param label string
---@return RexBridgeFoundPanel|nil
function R.find_panel(window, label)
  for _, layer in ipairs(window.layers or {}) do
    local blocks = layer.blocks or {}
    for _, block in ipairs(blocks) do
      if block.label == label then
        return {
          layer_id = layer.layer_id,
          block_id = block.block_id,
          kind = layer.kind,
          state = layer.state,
          block_count = #blocks,
        }
      end
    end
  end
  return nil
end

---May a leftover panel's layer be closed? Only when the panel is the layer's one block.
---session.close_layer closes EVERY block in the layer and ends their programs
---(`rex api describe session.close_layer`), so a float the user split, or a float with
---other panes that holds a block with the panel's label, is never closed.
---Tiled layers cannot be closed at all.
---@param found RexBridgeFoundPanel
---@return boolean
function R.layer_is_panel_only(found)
  return found.kind ~= "tiled" and found.block_count == 1
end

---@param window table
---@param found RexBridgeFoundPanel|nil
---@return RexBridgePanelState
function R.panel_state(window, found)
  if found == nil then
    return "missing"
  end
  local focused = window.focused_block_id == found.block_id
  if found.kind == "tiled" then
    return focused and "docked_focused" or "docked"
  end
  if found.state == "minimized" then
    return "minimized"
  end
  return focused and "focused" or "visible"
end

---The block whose cwd a new panel starts from: the action's block when it is in the
---target window (on a key press that is the focused pane), else the window's focused
---block.
---@param window table
---@param block_id string|nil
---@return string|nil
function R.cwd_block(window, block_id)
  if type(block_id) == "string" and block_id ~= "" and window_has_block(window, block_id) then
    return block_id
  end
  return window.focused_block_id
end

---Base name of a path or argv0, without a login shell's leading "-".
---@param value unknown
---@return string|nil
local function base_name(value)
  if type(value) ~= "string" or value == "" then
    return nil
  end
  local base = value:match("([^/]+)$") or value
  return (base:gsub("^%-", ""))
end

---The names a process goes by: script, argv0 and name (the docs label a process by
---the first of these that is present; the leftover check looks at all of them).
---@param proc table|nil  a process entry (foreground, child or an ancestor)
---@return string[]
function R.process_names(proc)
  local names = {}
  if type(proc) ~= "table" then
    return names
  end
  for _, field in ipairs({ "script", "argv0", "name" }) do
    local base = base_name(proc[field])
    if base ~= nil then
      table.insert(names, base)
    end
  end
  return names
end

---The label of a process: the first of script, argv0 and name that is present.
---@param proc table|nil
---@return string|nil
function R.process_label(proc)
  return R.process_names(proc)[1]
end

---@param proc table|nil
---@param wanted string
---@return boolean
local function goes_by(proc, wanted)
  for _, name in ipairs(R.process_names(proc)) do
    if name == wanted then
      return true
    end
  end
  return false
end

---True when program runs in the terminal: as the foreground process or as one of its
---ancestors (Lazygit running a git hook, a nested Neovim, or a custom command).
---@param process table  com.superlogical.terminal.process reply
---@param program string
---@return boolean
function R.runs(process, program)
  if goes_by(process.foreground, program) then
    return true
  end
  for _, proc in ipairs(process.ancestors or {}) do
    if goes_by(proc, program) then
      return true
    end
  end
  return false
end

---@param proc table|nil
---@return boolean
local function is_shell(proc)
  local label = R.process_label(proc)
  return label ~= nil and R.SHELL_NAMES[label] == true
end

---True when the terminal shows a plain shell: the foreground is a shell and every
---process between it and the terminal's own program is a shell too. Claude running a
---Bash tool has claude among the ancestors, so it is not a plain shell.
---@param process table
---@return boolean
function R.is_plain_shell(process)
  if not is_shell(process.foreground) then
    return false
  end
  for _, proc in ipairs(process.ancestors or {}) do
    if not is_shell(proc) then
      return false
    end
  end
  return true
end

---Does this step reuse a found panel, so that the leftover check must run first?
---After a server restart Rex restores panes with their labels, but Lazygit does not
---resume, so a "lazygit" panel can be a plain shell. Lazygit: every step that shows,
---raises, resizes or reports a floating panel. Claude: only op=ensure. Docked panels
---are never replaced (close_layer cannot close the tiled layer).
---@param name string
---@param op string
---@param step RexBridgePanelStep
---@param found RexBridgeFoundPanel|nil
---@return boolean
function R.needs_leftover_check(name, op, step, found)
  if found == nil or found.kind == "tiled" then
    return false
  end
  local reuse = step == "show" or step == "raise" or step == "resize" or step == "resize_show" or step == "report"
  if not reuse then
    return false
  end
  if name == "lazygit" then
    return true
  end
  return name == "claude" and op == "ensure"
end

---Has the terminal's own program ended? (last_exit is null while it runs.)
---@param process table
---@return boolean
function R.has_ended(process)
  return type(process.last_exit) == "table"
end

---Is a found panel a leftover to close and create again? Only called after
---needs_leftover_check. An unreadable process (nil foreground) is never a leftover:
---when in doubt, keep the user's pane.
---@param name string
---@param process table|nil  com.superlogical.terminal.process reply
---@return boolean
function R.is_leftover(name, process)
  if type(process) ~= "table" or type(process.foreground) ~= "table" then
    return false
  end
  if name == "lazygit" then
    return not R.runs(process, "lazygit")
  end
  if name == "claude" then
    return R.is_plain_shell(process)
  end
  return false
end

---The step after a leftover was found: always a create; with focus unless op=ensure.
---@param op string
---@return RexBridgePanelStep
function R.replace_step(op)
  if op == "ensure" then
    return "create_quiet"
  end
  return "create"
end

---Split LG_CONFIG_FILE (a comma-separated list, as Lazygit reads it) and keep the
---files that exist. Relative entries are dropped: Lazygit would resolve them against
---its own cwd, which is not the server's, so they cannot be checked from here.
---@param list string
---@param exists fun(path: string): boolean
---@return string[]
local function existing_from_list(list, exists)
  local files = {}
  for entry in list:gmatch("[^,]+") do
    local path = entry:match("^%s*(.-)%s*$")
    if path:sub(1, 1) == "/" and exists(path) then
      table.insert(files, path)
    end
  end
  return files
end

---@param getenv fun(name: string): string|nil
---@param name string
---@return string|nil  the value, or nil when unset or empty
local function env_value(getenv, name)
  local value = getenv(name)
  if value == nil or value == "" then
    return nil
  end
  return value
end

---Where Lazygit could keep the user's config.yml, in the order it is looked for.
---@param getenv fun(name: string): string|nil
---@return string[]
function R.lazygit_config_candidates(getenv)
  local candidates = {}
  local config_dir = env_value(getenv, "CONFIG_DIR")
  if config_dir ~= nil then
    table.insert(candidates, config_dir .. "/config.yml")
  end
  local xdg = env_value(getenv, "XDG_CONFIG_HOME")
  if xdg ~= nil then
    table.insert(candidates, xdg .. "/lazygit/config.yml")
  end
  local home = env_value(getenv, "HOME")
  if home ~= nil then
    table.insert(candidates, home .. "/.config/lazygit/config.yml")
    table.insert(candidates, home .. "/Library/Application Support/lazygit/config.yml")
  end
  return candidates
end

---The user's own Lazygit config files, resolved like Lazygit does:
---  1. LG_CONFIG_FILE set: its comma-separated files that exist (nothing else; this is
---     what Lazygit itself reads when that variable is set);
---  2. else the first that exists of $CONFIG_DIR/config.yml,
---     $XDG_CONFIG_HOME/lazygit/config.yml, ~/.config/lazygit/config.yml and
---     ~/Library/Application Support/lazygit/config.yml.
---Gotcha: the Rex server's env often lacks the shell's XDG_CONFIG_HOME and
---LG_CONFIG_FILE, so ~/.config is probed even when XDG_CONFIG_HOME is unset.
---Pure: the env and the file system come in as functions.
---@param getenv fun(name: string): string|nil
---@param exists fun(path: string): boolean
---@return string[] files  empty when the user has no config.yml
function R.lazygit_user_configs(getenv, exists)
  local list = env_value(getenv, "LG_CONFIG_FILE")
  if list ~= nil then
    return existing_from_list(list, exists)
  end
  for _, path in ipairs(R.lazygit_config_candidates(getenv)) do
    if exists(path) then
      return { path }
    end
  end
  return {}
end

---Lazygit's --use-config-file value: the user's config files first, then bridge.yml
---on top. --use-config-file replaces Lazygit's own lookup (it sets LG_CONFIG_FILE for
---Lazygit), so the user's files must be in this list or they are not read at all.
---@param user_configs string[]
---@param bridge_config string
---@return string
function R.lazygit_config_files(user_configs, bridge_config)
  local files = {}
  for _, path in ipairs(user_configs) do
    table.insert(files, path)
  end
  table.insert(files, bridge_config)
  return table.concat(files, ",")
end

---The command of a panel, or nil for the shell drawer (your interactive login shell).
---@param name string
---@param lazygit_config_files string
---@param bin_dir string|nil  test only: absolute dir of stub programs
---@return string[]|nil
function R.command(name, lazygit_config_files, bin_dir)
  local argv
  if name == "lazygit" then
    argv = { "lazygit", "--use-config-file", lazygit_config_files }
  elseif name == "claude" then
    argv = { "claude" }
  else
    return nil
  end
  if bin_dir ~= nil then
    argv[1] = bin_dir .. "/" .. argv[1]
  end
  return argv
end

---The session.new_layer arguments. The label is a field of the block node, not an
---option; options.command must be an array (a string fails to unmarshal).
---@param p { name: string, window_id: string, bounds: number[], focus: boolean, cwd: string, command: string[]|nil }
---@return table
function R.new_layer_args(p)
  local spec = R.PANELS[p.name]
  local env = {}
  for k, v in pairs(spec.env) do
    env[k] = v
  end
  local options = { cwd = p.cwd, env = env }
  if p.command ~= nil then
    options.command = p.command
    options.interactive = spec.interactive
  end
  return {
    window_id = p.window_id,
    bounds = p.bounds,
    focus = p.focus,
    layout = { block = { flavor = R.SHELL_FLAVOR, label = spec.label, options = options } },
  }
end

return R
