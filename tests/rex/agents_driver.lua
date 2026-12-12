-- Headless Neovim driver for scripts/lib/rex-agents.inc.sh (sourced by scripts/test-rex.sh). Not a
-- busted spec. Run as:
--   nvim --headless --clean -l tests/rex/agents_driver.lua
-- with REX_SERVER / REX_BLOCK of the SCRATCH server only, REX_BRIDGE_STATE in the
-- scratch dir, and DRIVER_DIR = a dir for the hand-shake files:
--   DRIVER_DIR/scan.json     the first scan (written by this driver)
--   DRIVER_DIR/ready         this driver waits for events now
--   DRIVER_DIR/changed       the test script changed the stub's status (it writes it)
--   DRIVER_DIR/result.json   everything else (written by this driver, last)
-- Each step has its own deadline; the whole run stops after DRIVER_DEADLINE_MS.
--
-- DRIVER_MODE=leave: the real exit path instead. Start, count the rex processes
-- this Neovim spawns while the test script changes the focus (focus changes must
-- not re-read known blocks), write result-leave.json, then quit
-- with :qa! WITHOUT calling watch.stop(): the VimLeavePre autocmd must stop the
-- stream. Hand-shake files: leave-ready (written here), focused (by the script).

local DRIVER_DEADLINE_MS = 40000

local dir = assert(os.getenv("DRIVER_DIR"), "DRIVER_DIR is required")
local repo = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")
vim.opt.runtimepath:prepend(repo)

local result = { steps = {} }

---@param path string
---@param value table
local function write_json(path, value)
  local fh = assert(io.open(path, "w"))
  assert(fh:write(vim.json.encode(value)))
  assert(fh:close())
end

---@param pred fun(): boolean
---@param ms integer
---@return boolean
local function wait(pred, ms)
  return vim.wait(ms, pred, 20)
end

local finished = false
local function finish(code)
  if finished then
    return
  end
  finished = true
  result.exit = code
  -- Stop our `rex events` process before leaving (os.exit skips VimLeavePre); the
  -- test script also checks that no stream outlives this Neovim.
  local loaded_watch = package.loaded["rex-bridge.watch"]
  if loaded_watch ~= nil then
    loaded_watch.stop()
    vim.wait(700) -- SIGTERM, then SIGKILL after rex.lua's grace (500 ms) if needed
  end
  write_json(dir .. "/result.json", result)
  os.exit(code)
end

vim.defer_fn(function()
  result.error = "driver deadline reached"
  finish(3)
end, DRIVER_DEADLINE_MS)

---Fire our VimEnter start autocmd (nvim -l runs the script before VimEnter).
local function fire_start()
  if vim.fn.exists("#RexBridgeStart") == 1 then
    vim.api.nvim_exec_autocmds("VimEnter", { group = "RexBridgeStart", modeline = false })
  end
end

---DRIVER_MODE=leave (see the header).
local function leave_mode()
  local bridge = require("rex-bridge")
  local agents = require("rex-bridge.agents")
  local watch = require("rex-bridge.watch")
  assert(bridge.setup({ log_level = "debug" }))
  fire_start()
  result.stream_up = wait(function()
    return (watch.status()) == "up" and agents.scanned()
  end, 10000)
  -- rex.lua looks vim.system up at each spawn, so this counts every rex process.
  local counts = { views = 0, block_reads = 0, other = 0 }
  local orig_system = vim.system
  vim.system = function(cmd, opts, on_exit)
    local line = table.concat(cmd, " ")
    if line:find("session.view", 1, true) then
      counts.views = counts.views + 1
    elseif line:find("block.method", 1, true) then
      counts.block_reads = counts.block_reads + 1
    else
      counts.other = counts.other + 1
    end
    return orig_system(cmd, opts, on_exit)
  end
  write_json(dir .. "/leave-ready", {})
  result.focused_seen = wait(function()
    return vim.uv.fs_stat(dir .. "/focused") ~= nil
  end, 15000)
  vim.wait(800) -- the 150 ms debounce and the light scan
  vim.system = orig_system
  result.counts = counts
  result.agents = #agents.list()
  result.exit = 0
  write_json(dir .. "/result-leave.json", result)
  finished = true
  vim.cmd("qa!") -- VimLeavePre -> watch.stop()
end

if os.getenv("DRIVER_MODE") == "leave" then
  local ok, err = pcall(leave_mode)
  if not ok then
    result.error = tostring(err)
    finish(2)
  end
  return
end

local ok, run_err = pcall(function()
  local bridge = require("rex-bridge")
  local agents = require("rex-bridge.agents")
  local jump = require("rex-bridge.jump")
  local statusline = require("rex-bridge.statusline")
  local target = require("rex-bridge.target")
  local watch = require("rex-bridge.watch")

  assert(bridge.setup({ log_level = "debug" }))
  result.enabled = bridge.status().rex.enabled
  result.keys = bridge.status().keys
  fire_start()

  -- 1. Discovery: the first scan (setup schedules it with the stream).
  result.steps.stream_up = wait(function()
    return (watch.status()) == "up" and agents.scanned()
  end, 10000)
  local list = nil
  agents.scan(function(l, err)
    list = l or {}
    result.scan_err = err
  end)
  wait(function()
    return list ~= nil
  end, 10000)
  write_json(dir .. "/scan.json", { list = list or {} })

  -- 2. Events: the test script changes the "api" stub to blocked; the stream brings it.
  write_json(dir .. "/ready", {})
  wait(function()
    return vim.uv.fs_stat(dir .. "/changed") ~= nil
  end, 10000)
  local api = nil
  for _, a in ipairs(list or {}) do
    if a.name == "api" then
      api = a
    end
  end
  result.steps.event_seen = api ~= nil
    and wait(function()
      local now = agents.get(api.block_id)
      return now ~= nil and now.shown == "needs you"
    end, 10000)
  result.badge = statusline.text()

  -- 3. <leader>aj: resolve (one Claude in this tab -> auto), then bridge_focus.
  local focused = nil
  local orig = jump.focus_block
  jump.focus_block = function(block, name, cb)
    orig(block, name, function(outcome)
      focused = { block = block, outcome = outcome }
      if cb then
        cb(outcome)
      end
    end)
  end
  jump.to_target()
  wait(function()
    return focused ~= nil
  end, 10000)
  jump.focus_block = orig
  result.focused = focused
  result.target = target.get()
  local uuid = require("rex-bridge.state").block_uuid(vim.env.REX_BLOCK)
  result.target_file = require("rex-bridge.state").path("target-" .. uuid .. ".json")
end)
if not ok then
  result.error = tostring(run_err)
  finish(2)
else
  finish(0)
end
