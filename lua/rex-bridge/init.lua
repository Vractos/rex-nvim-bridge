-- rex-bridge: entry point. setup(opts) validates the config, detects Rex and, only
-- inside Rex, wires the Rex features: the event stream
-- (watch.lua), the agents cache, the sticky target, the statusline refresh and the
-- keys <leader>as (picker), <leader>aj (jump to Claude), <leader>aa / aA / at
-- (send to Claude, send.lua). :RexBridge exists always.
--
-- The plugin always loads (the README's lazy.nvim spec has lazy = false and no
-- `cond`). So setup() must be cheap and must never fail outside Rex: it makes NO Rex
-- call itself. The stream and the first scan start after startup (VimEnter, then
-- vim.schedule); both are async processes, so the UI never waits on Rex.

local agents = require("rex-bridge.agents")
local config = require("rex-bridge.config")
local log = require("rex-bridge.log")
local rex = require("rex-bridge.rex")
local target = require("rex-bridge.target")

---@class RexBridgeDetection
---@field enabled boolean     true when Rex features can run
---@field block string|nil    $REX_BLOCK when set
---@field bin string|nil      absolute path of rex when found
---@field reason string       one line: why enabled or not
---@field severity "ok"|"info"|"error"  "error" when Rex looks intended but is broken

---@class RexBridgeStatus
---@field setup_done boolean
---@field config RexBridgeConfig|nil
---@field config_errors string[]
---@field rex RexBridgeDetection|nil
---@field keys RexBridgeKeyResult|nil

local M = {}

M.VERSION = "0.1.0"
-- How long after setup() the stale STATE cleanup runs.
M.CLEANUP_DELAY_MS = 2000
local VERSION_ERROR = "rex-bridge needs Neovim 0.10 or newer"

---@type RexBridgeStatus
local status = { setup_done = false, config = nil, config_errors = {}, rex = nil, keys = nil }

---@type integer|nil  the VimEnter autocmd that starts the stream after startup
local start_autocmd = nil
-- Bumped by every setup(). A start scheduled by an older setup() does nothing.
local generation = 0

---Decide whether Rex features can run. Pure: inputs are passed in.
---Rex API revision 31 no longer sets REX_SESSION; panes only get REX_BLOCK.
---@param block string|nil   value of $REX_BLOCK
---@param bin string|nil     result of vim.fn.exepath("rex")
---@return RexBridgeDetection
function M.detect(block, bin)
  if block == nil or block == "" then
    return {
      enabled = false,
      block = nil,
      bin = bin,
      reason = "REX_BLOCK is not set: not in a Rex pane",
      severity = "info",
    }
  end
  if not block:match("^block:[%w%-]+$") then
    return {
      enabled = false,
      block = block,
      bin = bin,
      reason = ("REX_BLOCK is not a block id: %s"):format(block),
      severity = "error",
    }
  end
  if bin == nil or bin == "" then
    return {
      enabled = false,
      block = block,
      bin = nil,
      reason = "REX_BLOCK is set but rex is not on PATH",
      severity = "error",
    }
  end
  return { enabled = true, block = block, bin = bin, reason = "Rex found", severity = "ok" }
end

---Detect from the current environment.
---@private
---@return RexBridgeDetection
function M.detect_env()
  return M.detect(vim.env.REX_BLOCK, vim.fn.exepath("rex"))
end

---The keys: each gets a <Plug>(RexBridge*) mapping and, unless `keymaps = false`,
---a default key prefix .. suffix (<leader>as, <leader>aj, <leader>aa, ...).
---@return RexBridgeKeySpec[]
local function key_specs()
  local jump = require("rex-bridge.jump")
  local send = require("rex-bridge.send")
  return {
    { suffix = "s", plug = "RexBridgePick", modes = { "n" }, desc = "Agent picker (Claude)", fn = jump.pick },
    { suffix = "j", plug = "RexBridgeJump", modes = { "n" }, desc = "Jump to Claude", fn = jump.to_target },
    {
      suffix = "a",
      plug = "RexBridgeSend",
      modes = { "n", "x" },
      desc = "Send to Claude (draft)",
      fn = send.key_send({ jump = false }),
    },
    {
      suffix = "A",
      plug = "RexBridgeSendJump",
      modes = { "n", "x" },
      desc = "Send to Claude, then jump",
      fn = send.key_send({ jump = true }),
    },
    {
      suffix = "t",
      plug = "RexBridgeSendText",
      modes = { "n", "x" },
      desc = "Send exact text to Claude",
      fn = send.key_text(),
    },
  }
end

---The block the fallback poll reads: the target, else the Claude the badge shows
---(the one target.resolve would pick).
---@return string|nil
local function poll_block()
  local t = target.get()
  if t ~= nil then
    return t.block_id
  end
  local agent = target.choose(agents.list())
  return agent and agent.block_id or nil
end

---Start the event stream and the first scan (after startup).
---@param block string
---@param gen integer  the setup() generation that asked for it
local function start_watching(block, gen)
  if gen ~= generation or not rex.is_configured() then
    return -- a later setup() replaced this one
  end
  local watch = require("rex-bridge.watch")
  local statusline = require("rex-bridge.statusline")
  local ok, err = watch.start({
    own_block = block,
    handlers = {
      on_status = agents.on_status,
      on_status_removed = agents.on_status_removed,
      on_process = agents.on_process,
      on_gone = agents.on_gone,
      invalidate_view = agents.invalidate_view,
      resync = agents.resync,
      poll = function(cb)
        local b = poll_block()
        if b == nil then
          cb(false)
          return
        end
        agents.poll_block(b, cb)
      end,
      on_state = function()
        statusline.request_refresh()
      end,
    },
  })
  if not ok then
    log.notify("error", "cannot start the Rex event stream: " .. tostring(err))
    return
  end
  agents.scan()
end

---Remove stale STATE files once, a while after startup, so it never delays it.
---A failure is logged, never shown: nothing the user does depends on it.
---@param gen integer  the setup() generation that asked for it
local function schedule_cleanup(gen)
  vim.defer_fn(function()
    if gen ~= generation or not rex.is_configured() then
      return -- a later setup() replaced this one, or Rex is off now
    end
    -- Gotcha: cleanup_stale can return a count AND an error (some files removed,
    -- some not), so the error is checked, not the count.
    local removed, err = require("rex-bridge.state").cleanup_stale()
    if err ~= nil then
      log.warn("setup: stale STATE cleanup failed", { removed = removed, code = err.code, err = err.msg })
    elseif removed ~= nil and removed > 0 then
      log.debug("setup: stale STATE files removed", { removed = removed })
    end
  end, M.CLEANUP_DELAY_MS)
end

---Wire the Rex features for this block. Makes no Rex call itself.
---@param block string
---@param cfg RexBridgeConfig
local function enable_rex(block, cfg)
  local statusline = require("rex-bridge.statusline")
  local watch = require("rex-bridge.watch")
  agents.configure(block)
  target.configure(block)
  require("rex-bridge.send").configure(cfg)
  agents.subscribe(function()
    watch.set_own_window(agents.own_window())
    statusline.request_refresh()
  end)
  -- The <Plug> mappings are set even with keymaps = false; status.keys stays nil then.
  status.keys = require("rex-bridge.keymaps").apply(key_specs(), config.keymap_prefix(cfg.keymaps))
  local gen = generation
  schedule_cleanup(gen)
  if vim.v.vim_did_enter == 1 then
    vim.schedule(function()
      start_watching(block, gen)
    end)
    return
  end
  start_autocmd = vim.api.nvim_create_autocmd("VimEnter", {
    group = vim.api.nvim_create_augroup("RexBridgeStart", { clear = true }),
    once = true,
    callback = function()
      start_autocmd = nil
      vim.schedule(function()
        start_watching(block, gen)
      end)
    end,
  })
end

---Undo enable_rex (a second setup(), or Rex off).
local function disable_rex()
  if start_autocmd ~= nil then
    local ok, err = pcall(vim.api.nvim_del_autocmd, start_autocmd)
    if not ok then
      log.debug("setup: start autocmd already gone", { err = tostring(err) })
    end
    start_autocmd = nil
  end
  if package.loaded["rex-bridge.watch"] then
    require("rex-bridge.watch").stop()
  end
  if package.loaded["rex-bridge.keymaps"] then
    require("rex-bridge.keymaps").clear()
  end
  if package.loaded["rex-bridge.send"] then
    require("rex-bridge.send").reset()
  end
  agents.reset()
  target.reset()
end

---@param opts table|nil
---@return boolean ok
---@return string[]|nil errors
function M.setup(opts)
  -- Checked first: the code below needs vim.uv, vim.system and vim.fs.root (0.10).
  -- Loading this file on an older Neovim is safe (the modules required at the top
  -- only capture vim.uv, which is nil there, and call nothing at load). Plain
  -- vim.notify, not log.notify: writing the log file needs vim.uv.
  if vim.fn.has("nvim-0.10") == 0 then
    vim.notify(VERSION_ERROR, vim.log.levels.ERROR)
    return false, { VERSION_ERROR }
  end
  generation = generation + 1
  disable_rex()
  rex.reset()
  status = { setup_done = true, config = nil, config_errors = {}, rex = nil, keys = nil }
  require("rex-bridge.command").create()

  local cfg, errors = config.resolve(opts)
  if cfg == nil then
    status.config_errors = errors
    log.notify("error", "invalid setup() options: " .. table.concat(errors, "; "), { errors = errors })
    return false, errors
  end
  status.config = cfg
  local level_ok, level_err = log.set_level(cfg.log_level)
  if not level_ok then
    -- config.resolve already checked the level; reaching this is a bug, so report it.
    log.notify("error", "cannot set log level: " .. tostring(level_err))
    return false, { tostring(level_err) }
  end

  local detection = M.detect_env()
  status.rex = detection
  if not detection.enabled then
    if detection.severity == "error" then
      -- Rex looks intended but is broken (e.g. rex not on PATH): tell the user loudly.
      log.notify("error", detection.reason .. "; Rex features are off")
    else
      -- debug, not info: the plugin always loads, so a normal Neovim outside
      -- Rex must not append a log line at every start.
      log.debug(detection.reason .. "; Rex features are off")
    end
    return true, nil
  end

  local configured, configure_err = rex.configure({ bin = detection.bin, block = detection.block })
  if not configured then
    detection.enabled = false
    detection.severity = "error"
    detection.reason = "cannot configure rex: " .. tostring(configure_err)
    log.notify("error", detection.reason)
    return true, nil
  end
  enable_rex(detection.block, cfg)
  log.info("Rex features on", { block = detection.block, bin = detection.bin })
  return true, nil
end

---Current state, for :checkhealth, :RexBridge status and later modules. A copy.
---@return RexBridgeStatus
function M.status()
  return vim.deepcopy(status)
end

---Show a bridge panel: create it, or show and focus it. Outside Rex only
---"lazygit" works (through Snacks.lazygit).
---@param name RexBridgePanelName  "lazygit"|"claude"|"shell"
function M.panel(name)
  require("rex-bridge.panels").show(name)
end

---The lualine component: the Claude badge, hidden outside Rex.
---@return table
function M.statusline()
  return require("rex-bridge.statusline").component()
end

return M
