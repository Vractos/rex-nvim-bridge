-- :checkhealth rex-bridge, with rex.lua driven by fake runners (no live Rex session).

local h = dofile("tests/helpers.lua")
local health = require("rex-bridge.health")
local log = require("rex-bridge.log")
local rex = require("rex-bridge.rex")

-- Gotcha (Neovim 0.10): plenary's harness runs `set rtp+=.` and the specs run from the
-- repo root, so 'runtimepath' also finds ./lua/rex-bridge/health.lua. 0.10's
-- :checkhealth normalizes that path to the relative "lua/rex-bridge/health.lua", names
-- it "lua.rex-bridge" and runs require("lua.rex-bridge.health").check() as a second
-- check (0.11 makes the path absolute first). Installed plugins sit on 'runtimepath'
-- by absolute path, and minimal_init.lua already adds the repo that way, so "." only
-- doubles the check here.
vim.opt.runtimepath:remove(".")

local BLOCK = "block:01a20a62-5a24-7320-a7ce-a65f4c07aca6"
local BIN = "/fake/bin/rex"

local VIEW_OK = { code = 0, stdout = '{"session_id":"session:1","label":"main","revision":3}', stderr = "" }
local VERSION_OK = { code = 0, stdout = '{"rex_version":"1.0.1","api_revision":31}', stderr = "" }

---A fresh rex-bridge module, as if Neovim just started (setup() not run).
---@return table bridge
local function fresh_bridge()
  package.loaded["rex-bridge"] = nil
  return require("rex-bridge")
end

---Run setup() with a given detection, then swap in a fake runner.
---Spawn order in health.lua: session.view first, then server.version.
---@param block string|nil
---@param runner function|nil
local function setup_with(block, runner)
  local bridge = fresh_bridge()
  bridge.detect_env = function()
    return bridge.detect(block, BIN)
  end
  assert.is_true(bridge.setup({}))
  if runner ~= nil then
    assert.is_true(rex.configure({ bin = BIN, block = BLOCK, runner = runner }))
  end
end

---A runner that starts a new hanging fake process per spawn.
---@param behavior FakeProcBehavior
---@return function runner
---@return FakeProc[] procs
local function hanging_runners(behavior)
  local procs = {}
  local function runner(cmd, opts, on_exit)
    local one, proc = h.hanging_runner(behavior)
    table.insert(procs, proc)
    return one(cmd, opts, on_exit)
  end
  return runner, procs
end

---Run :checkhealth rex-bridge and return the report text.
---@return string
local function run_health()
  vim.cmd("checkhealth rex-bridge")
  -- Gotcha: since Neovim 0.13 :checkhealth runs the checks in a vim.async task and
  -- writes the report on a later event-loop tick, so the buffer is still empty when
  -- the command returns. Every version sets filetype=checkhealth once the report is
  -- written (0.10-0.12 before the command returns), so wait for that.
  local buf = vim.api.nvim_get_current_buf()
  local done = vim.wait(10000, function()
    return vim.bo[buf].filetype == "checkhealth"
  end, 10)
  assert.is_true(done, ":checkhealth did not finish writing its report")
  local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  vim.cmd("bwipeout!")
  return text
end

---@param text string
---@param needle string
local function has(text, needle)
  assert.is_not_nil(text:find(needle, 1, true), ("expected %q in:\n%s"):format(needle, text))
end

describe(":checkhealth rex-bridge", function()
  local saved

  before_each(function()
    saved = {
      call = rex.CALL_PROCESS_TIMEOUT_MS,
      grace = rex.KILL_GRACE_MS,
      wait_ms = health.wait_ms,
      addon_timeout = health.ADDON_TIMEOUT_MS,
    }
  end)

  after_each(function()
    rex.CALL_PROCESS_TIMEOUT_MS = saved.call
    rex.KILL_GRACE_MS = saved.grace
    health.wait_ms = saved.wait_ms
    health.ADDON_TIMEOUT_MS = saved.addon_timeout
    rex.reset()
    log._reset_write_error()
    fresh_bridge()
  end)

  it("warns when setup() has not run", function()
    fresh_bridge()
    local text = run_health()
    has(text, "setup() has not run")
    has(text, "Rex checks need a successful setup()")
  end)

  it("shows config errors", function()
    local notes, restore = h.capture_notify()
    local ok = fresh_bridge().setup({ bogus = 1 })
    restore()
    assert.is_false(ok)
    assert.are.equal(1, #notes)
    local text = run_health()
    has(text, "invalid setup() options")
    has(text, "bogus: unknown option")
  end)

  it("reports Rex off, without an error, when REX_BLOCK is unset", function()
    setup_with(nil, nil)
    local text = run_health()
    has(text, "config valid (log_level=info)")
    has(text, "REX_BLOCK is not set: not in a Rex pane; Rex features are off")
    assert.is_nil(text:find("ERROR", 1, true))
  end)

  it("shows rex, block, server version and the resolved session", function()
    local runner, runs = h.fake_runner({ VIEW_OK, VERSION_OK })
    setup_with(BLOCK, runner)
    local text = run_health()
    has(text, "rex found: " .. BIN)
    has(text, "block: " .. BLOCK .. " (every call uses -s $REX_BLOCK)")
    has(text, "OK Rex server 1.0.1, API revision 31")
    has(text, 'OK resolved session session:1 (label "main", revision 3)')
    has(text, "STATE dir " .. vim.env.REX_BRIDGE_STATE .. " (from REX_BRIDGE_STATE) is writable")
    assert.are.equal(3, #runs)
    assert.are.equal("session.view", runs[1].cmd[9])
    assert.are.equal("server.version", runs[2].cmd[9])
    assert.are.equal("bridge_status", runs[3].cmd[11])
  end)

  it("warns on an API revision other than 31", function()
    local runner =
      h.fake_runner({ VIEW_OK, { code = 0, stdout = '{"rex_version":"1.1.0","api_revision":32}', stderr = "" } })
    setup_with(BLOCK, runner)
    local text = run_health()
    has(text, "WARNING Rex server 1.1.0, API revision 32")
    has(text, "This plugin was tested against Rex API revision 31; newer revisions may change behaviour.")
    assert.is_nil(text:find("DESIGN", 1, true))
  end)

  it("gives target_gone advice when our block is gone", function()
    local runner = h.fake_runner({
      { code = 3, stdout = "", stderr = 'Error: session target "' .. BLOCK .. '" not found: no open block\n' },
      VERSION_OK,
    })
    setup_with(BLOCK, runner)
    local text = run_health()
    has(text, "ERROR session.view failed (target_gone)")
    has(text, "restart Neovim in a Rex pane")
    has(text, "skipped: the Rex probe above failed")
  end)

  it("reports a server.version reply that is not an object", function()
    local runner = h.fake_runner({ VIEW_OK, { code = 0, stdout = "null", stderr = "" } })
    setup_with(BLOCK, runner)
    local text = run_health()
    has(text, "ERROR server.version returned no object")
    has(text, "OK resolved session session:1")
  end)

  it("reports a hung rex as timeout, not as no answer", function()
    rex.CALL_PROCESS_TIMEOUT_MS = 40
    rex.KILL_GRACE_MS = 30
    local runner, procs = hanging_runners({ on_term = { code = 130, signal = 0, stderr = "Error: interrupted\n" } })
    setup_with(BLOCK, runner)
    local text = run_health()
    has(text, "ERROR server.version failed (timeout): rex did not finish within 40 ms")
    has(text, "ERROR session.view failed (timeout): rex did not finish within 40 ms")
    assert.is_nil(text:find("no answer from rex", 1, true))
    assert.are.same({ 15 }, procs[1].signals)
  end)

  it("reports no answer when the probe outlives the wait", function()
    rex.CALL_PROCESS_TIMEOUT_MS = 100
    rex.KILL_GRACE_MS = 30
    health.wait_ms = function()
      return 30
    end
    local runner = hanging_runners({ on_term = { code = 130, signal = 0, stderr = "Error: interrupted\n" } })
    setup_with(BLOCK, runner)
    local text = run_health()
    has(text, "ERROR no answer from rex within 30 ms")
    vim.wait(200) -- let the backstop timers finish before the next test
  end)

  it("shows the last log write error", function()
    setup_with(nil, nil)
    log.last_write_error = "disk full"
    local text = run_health()
    has(text, "last log write failed: disk full")
  end)

  it("warns when the log could not be rotated", function()
    setup_with(nil, nil)
    log.last_rotate_error = "EACCES: permission denied"
    local text = run_health()
    log.last_rotate_error = nil
    has(text, "WARNING cannot rotate the log file (it keeps growing): EACCES: permission denied")
  end)

  it("says nothing about rotation when it works", function()
    setup_with(nil, nil)
    local text = run_health()
    assert.is_nil(text:find("rotate", 1, true))
  end)
  describe("Rex add-on (bridge_status)", function()
    it("shows OK with the module version and only runs bridge_status", function()
      local runner, runs = h.fake_runner({
        VIEW_OK,
        VERSION_OK,
        { code = 0, stdout = '{"ok":true,"version":"0.1.0","protocol":1}', stderr = "" },
      })
      setup_with(BLOCK, runner)
      local text = run_health()
      has(text, "OK Rex add-on rex_bridge 0.1.0 loaded (protocol 1)")
      assert.is_nil(text:find("WARNING", 1, true))
      assert.is_nil(text:find("ERROR", 1, true))
      assert.are.equal(3, #runs)
      -- Read-only: the one action call is bridge_status on our own block, no args.
      assert.are.same({
        BIN,
        "--autostart=false",
        "--timeout",
        "30s",
        "do",
        "--json",
        "-s",
        BLOCK,
        "-b",
        BLOCK,
        "bridge_status",
        "--args",
        "-",
      }, runs[3].cmd)
      assert.are.equal("{}", runs[3].opts.stdin)
    end)

    it("accepts a newer protocol", function()
      local runner = h.fake_runner({
        VIEW_OK,
        VERSION_OK,
        { code = 0, stdout = '{"ok":true,"version":"0.2.0","protocol":2}', stderr = "" },
      })
      setup_with(BLOCK, runner)
      local text = run_health()
      has(text, "OK Rex add-on rex_bridge 0.2.0 loaded (protocol 2)")
      assert.is_nil(text:find("WARNING", 1, true))
    end)

    it("warns when the add-on reports no protocol or one that is too old", function()
      for _, reply in ipairs({ '{"ok":true,"version":"0.0.9"}', '{"ok":true,"version":"0.0.9","protocol":0}' }) do
        local runner = h.fake_runner({ VIEW_OK, VERSION_OK, { code = 0, stdout = reply, stderr = "" } })
        setup_with(BLOCK, runner)
        local text = run_health()
        has(
          text,
          "WARNING Rex add-on rex_bridge 0.0.9 is older than this plugin expects; run `rex config reload` (and update the snippet if the README asks)"
        )
        assert.is_nil(text:find("loaded (protocol", 1, true), reply)
        assert.is_nil(text:find("ERROR", 1, true), reply)
      end
    end)

    it("warns (not errors) when the action does not exist", function()
      local runner = h.fake_runner({
        VIEW_OK,
        VERSION_OK,
        { code = 1, stdout = "", stderr = 'Error: no action named "bridge_status". Run "rex actions" to list them.\n' },
      })
      setup_with(BLOCK, runner)
      local text = run_health()
      has(text, "WARNING Rex add-on not loaded")
      has(text, "Append rex/snippet.lua to ~/.config/rex/init.lua")
      assert.is_nil(text:find("ERROR", 1, true))
    end)

    it("warns with Rex's message when the module failed to load", function()
      local runner = h.fake_runner({
        VIEW_OK,
        VERSION_OK,
        {
          code = 1,
          stdout = "",
          stderr = 'Error: rex_bridge failed to load: rex_bridge.setup: unknown option "bogus"\n',
        },
      })
      setup_with(BLOCK, runner)
      local text = run_health()
      has(text, 'WARNING rex_bridge failed to load: rex_bridge.setup: unknown option "bogus"')
      has(text, "rex config check")
      assert.is_nil(text:find("Rex add-on not loaded", 1, true))
      assert.is_nil(text:find("ERROR", 1, true))
    end)

    it("warns on an unexpected reply", function()
      local runner = h.fake_runner({ VIEW_OK, VERSION_OK, { code = 0, stdout = '{"ok":false}', stderr = "" } })
      setup_with(BLOCK, runner)
      local text = run_health()
      has(text, "WARNING bridge_status gave an unexpected reply")
      assert.is_nil(text:find("ERROR", 1, true))
    end)

    it("gives up on a hung bridge_status after its short timeout", function()
      health.ADDON_TIMEOUT_MS = 40
      rex.KILL_GRACE_MS = 30
      local answered, _ = h.fake_runner({ VIEW_OK, VERSION_OK })
      local hang, proc = h.hanging_runner({ on_term = { code = 130, signal = 0, stderr = "Error: interrupted\n" } })
      local spawned = 0
      local function runner(cmd, opts, on_exit)
        spawned = spawned + 1
        if spawned <= 2 then
          return answered(cmd, opts, on_exit)
        end
        return hang(cmd, opts, on_exit)
      end
      setup_with(BLOCK, runner)
      local text = run_health()
      has(text, "WARNING bridge_status failed (timeout): rex did not finish within 40 ms")
      assert.is_nil(text:find("ERROR", 1, true), "a timeout must stay a WARNING")
      assert.are.same({ 15 }, proc.signals)
    end)
  end)
end)
