-- rex-bridge.health: `:checkhealth rex-bridge`. Shows the setup, the STATE dir and
-- log file, whether rex was found, our block, the resolved session and the add-on.
--
-- Read-only: it never creates the STATE dir and only makes read-only Rex calls
-- (session.view, server.version, and the bridge_status action, which only returns
-- the module version or its load error; rex/rex_bridge.lua, rex/snippet.lua).
--
-- Gotcha: checkhealth is synchronous, so after starting the async Rex calls it pumps
-- the event loop with vim.wait until they answer (at most M.wait_ms()). This runs only
-- when the user asks for :checkhealth; no other code waits on Rex.

local log = require("rex-bridge.log")
local rex = require("rex-bridge.rex")
local state = require("rex-bridge.state")

---@class RexBridgeHealthProbe
---@field done boolean
---@field view table|nil
---@field version table|nil
---@field view_err RexBridgeRexError|nil
---@field version_err RexBridgeRexError|nil

---@class RexBridgeAddonProbe
---@field done boolean
---@field value unknown|nil
---@field err RexBridgeRexError|nil

local M = {}

-- The Rex action the add-on and the snippet's fallback both define.
M.ADDON_STATUS_ACTION = "bridge_status"
-- bridge_status answers at once; a hung rex must not hold :checkhealth for the full
-- action timeout (35 s), so this call gets the short call backstop.
M.ADDON_TIMEOUT_MS = 5000
-- What `rex do` prints for an action nobody defined (checked against Rex API
-- revision 31):
--   Error: no action named "bridge_status". Run "rex actions" to list them.
local NO_ACTION_PATTERN = 'no action named "' .. M.ADDON_STATUS_ACTION .. '"'
-- The oldest add-on protocol (the `protocol` field of the bridge_status reply) this
-- plugin works with. An add-on with a lower protocol, or none, lacks actions or
-- reply fields the plugin relies on.
local MIN_PROTOCOL = 1
-- The snippet's fallback action raises this prefix (rex/snippet.lua).
local LOAD_ERROR_MARKER = "rex_bridge failed to load:"

-- The Rex API revision this plugin was tested against.
M.TARGET_API_REVISION = 31

-- Extra time on top of rex.lua's own backstop, so a hung rex shows as "timeout".
M.WAIT_SLACK_MS = 500

---How long :checkhealth waits for the Rex probe: rex.lua answers every call within
---CALL_PROCESS_TIMEOUT_MS + KILL_GRACE_MS, so "no answer" only shows on a bug.
---@return integer
function M.wait_ms()
  return rex.CALL_PROCESS_TIMEOUT_MS + rex.KILL_GRACE_MS + M.WAIT_SLACK_MS
end

local function check_setup()
  vim.health.start("rex-bridge: setup")
  local ok, bridge = pcall(require, "rex-bridge")
  if not ok then
    vim.health.error("cannot load rex-bridge: " .. tostring(bridge))
    return nil
  end
  local status = bridge.status()
  if not status.setup_done then
    vim.health.warn("setup() has not run", { 'Call require("rex-bridge").setup({}) (lazy.nvim does it via `opts`).' })
    return status
  end
  if #status.config_errors > 0 then
    vim.health.error("invalid setup() options:\n- " .. table.concat(status.config_errors, "\n- "))
    return status
  end
  vim.health.ok(("config valid (log_level=%s)"):format(status.config.log_level))
  if vim.fn.has("nvim-0.10") == 1 then
    vim.health.ok("Neovim has vim.system")
  else
    vim.health.error("Neovim 0.10+ is required (vim.system)")
  end
  return status
end

local function check_files()
  vim.health.start("rex-bridge: files")
  local dir, dir_err = state.dir()
  if dir == nil then
    vim.health.error("no STATE dir: " .. (dir_err and dir_err.msg or "unknown error"))
  else
    local source = (vim.env.REX_BRIDGE_STATE and vim.env.REX_BRIDGE_STATE ~= "") and " (from REX_BRIDGE_STATE)" or ""
    local stat = vim.uv.fs_stat(dir)
    if stat == nil then
      vim.health.info(("STATE dir %s%s does not exist yet; it is created on first write"):format(dir, source))
    elseif stat.type ~= "directory" then
      vim.health.error(("STATE path %s is not a directory"):format(dir))
    elseif vim.uv.fs_access(dir, "W") then
      vim.health.ok(("STATE dir %s%s is writable"):format(dir, source))
    else
      vim.health.error(("STATE dir %s is not writable"):format(dir))
    end
  end
  vim.health.info("log file: " .. log.file())
  if log.last_write_error ~= nil then
    vim.health.error("last log write failed: " .. log.last_write_error)
  end
  if log.last_rotate_error ~= nil then
    vim.health.warn("cannot rotate the log file (it keeps growing): " .. log.last_rotate_error)
  end
end

---Start the two read-only calls and wait for both.
---@return RexBridgeHealthProbe
local function probe_rex()
  ---@type RexBridgeHealthProbe
  local probe = { done = false }
  rex.all({
    function(cb)
      rex.call("session.view", nil, function(v, e)
        probe.view, probe.view_err = v, e
        cb(v, e)
      end)
    end,
    function(cb)
      rex.call("server.version", nil, function(v, e)
        probe.version, probe.version_err = v, e
        cb(v, e)
      end)
    end,
  }, function()
    probe.done = true
  end)
  vim.wait(M.wait_ms(), function()
    return probe.done
  end, 20)
  return probe
end

---@param probe RexBridgeHealthProbe
---@param waited_ms integer
local function report_probe(probe, waited_ms)
  if not probe.done then
    vim.health.error(("no answer from rex within %d ms"):format(waited_ms))
    return
  end
  if probe.version_err ~= nil then
    vim.health.error(("server.version failed (%s): %s"):format(probe.version_err.code, probe.version_err.msg))
  elseif type(probe.version) == "table" then
    local rev = probe.version.api_revision
    local line = ("Rex server %s, API revision %s"):format(tostring(probe.version.rex_version), tostring(rev))
    if rev == M.TARGET_API_REVISION then
      vim.health.ok(line)
    else
      vim.health.warn(line, {
        ("This plugin was tested against Rex API revision %d; newer revisions may change behaviour."):format(
          M.TARGET_API_REVISION
        ),
      })
    end
  else
    vim.health.error("server.version returned no object")
  end
  if probe.view_err ~= nil then
    local advice = {}
    if probe.view_err.code == "target_gone" then
      advice = { "Our block or its session is gone; restart Neovim in a Rex pane." }
    end
    vim.health.error(("session.view failed (%s): %s"):format(probe.view_err.code, probe.view_err.msg), advice)
  elseif type(probe.view) == "table" then
    vim.health.ok(
      ("resolved session %s (label %s, revision %s)"):format(
        tostring(probe.view.session_id),
        vim.inspect(probe.view.label),
        tostring(probe.view.revision)
      )
    )
  else
    vim.health.error("session.view returned no object")
  end
end

---How long :checkhealth waits for bridge_status (the call's own backstop + slack).
---@return integer
function M.addon_wait_ms()
  return M.ADDON_TIMEOUT_MS + rex.KILL_GRACE_MS + M.WAIT_SLACK_MS
end

---Run the bridge_status action on our own block and wait for its answer.
---@return RexBridgeAddonProbe
local function probe_addon()
  ---@type RexBridgeAddonProbe
  local probe = { done = false }
  rex.do_action(M.ADDON_STATUS_ACTION, nil, function(value, err)
    probe.value, probe.err, probe.done = value, err, true
  end, { process_timeout_ms = M.ADDON_TIMEOUT_MS })
  vim.wait(M.addon_wait_ms(), function()
    return probe.done
  end, 20)
  return probe
end

---@param msg string
---@return string
local function strip_error_prefix(msg)
  return (msg:gsub("^Error:%s*", ""))
end

---Report a loaded add-on: OK when it speaks at least MIN_PROTOCOL, else a warning
---(an add-on from before the protocol field has none).
---@param value { ok: true, version: string, protocol: unknown }
local function report_addon_version(value)
  local protocol = value.protocol
  if type(protocol) == "number" and protocol >= MIN_PROTOCOL then
    vim.health.ok(("Rex add-on rex_bridge %s loaded (protocol %s)"):format(value.version, tostring(protocol)))
    return
  end
  vim.health.warn(
    ("Rex add-on rex_bridge %s is older than this plugin expects; run `rex config reload` (and update the snippet if the README asks)"):format(
      value.version
    )
  )
end

---Report the add-on state. All problems are warnings: the add-on is optional and
---Neovim-side features work without it.
---@param probe RexBridgeAddonProbe
local function report_addon(probe)
  if not probe.done then
    vim.health.warn(("no answer from %s within %d ms"):format(M.ADDON_STATUS_ACTION, M.addon_wait_ms()))
    return
  end
  local err = probe.err
  if err ~= nil then
    local msg = err.msg or ""
    if msg:find(NO_ACTION_PATTERN, 1, true) then
      vim.health.warn("Rex add-on not loaded", {
        "Append rex/snippet.lua to ~/.config/rex/init.lua, then run `rex config reload` (see README.md).",
      })
    elseif msg:find(LOAD_ERROR_MARKER, 1, true) then
      vim.health.warn(strip_error_prefix(msg), {
        "Fix the error, then run `rex config reload`; `rex config check` shows the line.",
      })
    else
      vim.health.warn(("%s failed (%s): %s"):format(M.ADDON_STATUS_ACTION, err.code, msg))
    end
    return
  end
  local value = probe.value
  if type(value) == "table" and value.ok == true and type(value.version) == "string" then
    report_addon_version(value)
    return
  end
  vim.health.warn(("%s gave an unexpected reply: %s"):format(M.ADDON_STATUS_ACTION, vim.inspect(value)))
end

---Check the Rex add-on, but only when the server answered the basic probe: with a
---broken connection the action call would only repeat that error.
---@param rex_probe RexBridgeHealthProbe
local function check_addon(rex_probe)
  vim.health.start("rex-bridge: Rex add-on")
  if not rex_probe.done or rex_probe.view_err ~= nil or rex_probe.version_err ~= nil then
    vim.health.info("skipped: the Rex probe above failed")
    return
  end
  report_addon(probe_addon())
end

---@param status RexBridgeStatus|nil
local function check_rex(status)
  vim.health.start("rex-bridge: Rex")
  if status == nil or not status.setup_done or status.rex == nil then
    vim.health.info("Rex checks need a successful setup()")
    return
  end
  local detection = status.rex
  if not detection.enabled then
    if detection.severity == "error" then
      vim.health.error(detection.reason)
    else
      vim.health.info(detection.reason .. "; Rex features are off")
    end
    return
  end
  vim.health.ok("rex found: " .. detection.bin)
  vim.health.ok("block: " .. detection.block .. " (every call uses -s $REX_BLOCK)")
  if not rex.is_configured() then
    vim.health.error("rex wrapper is not configured although Rex was detected")
    return
  end
  local waited_ms = M.wait_ms()
  local probe = probe_rex()
  report_probe(probe, waited_ms)
  check_addon(probe)
end

function M.check()
  local status = check_setup()
  check_files()
  check_rex(status)
end

return M
