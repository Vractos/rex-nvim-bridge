-- rex-bridge.statusline: the lualine component.
--
-- * Reads only the caches of agents.lua, target.lua and watch.lua: ZERO Rex calls
--   per redraw. The caches are filled by the event stream and scans.
-- * Text: `claude: api idle|working|needs you|done|error`, `claude: api ?` (stream
--   down and the fallback poll failed), `claude: none`. Hidden outside Rex.
--   TODO(roadmap): a held-text count (`· 1 held`) and a file-conflict count
--   (`· 1 file conflict`) will be added to the badge.
-- * Refresh: on a change, at most once per 100 ms; lualine.refresh in pcall (errors
--   logged), else :redrawstatus.

local agents = require("rex-bridge.agents")
local log = require("rex-bridge.log")
local rex = require("rex-bridge.rex")
local target = require("rex-bridge.target")
local watch = require("rex-bridge.watch")

---@class RexBridgeBadge
---@field text string
---@field hl string   highlight group

local M = {}

M.REFRESH_MS = 100

local HL = {
  idle = "DiagnosticOk",
  done = "DiagnosticOk",
  working = "DiagnosticInfo",
  ["needs you"] = "DiagnosticError",
  error = "DiagnosticError",
  unknown = "DiagnosticWarn",
  exited = "Comment",
  none = "Comment",
  down = "DiagnosticWarn",
}

local last_refresh_ms = 0
local refresh_pending = false

---Build the badge from plain inputs. Pure (unit-tested).
---@param list RexBridgeAgent[]          agents.list()
---@param target_block string|nil        target block id
---@param watch_state RexBridgeWatchState
---@param poll_ok boolean|nil
---@return RexBridgeBadge
function M.badge(list, target_block, watch_state, poll_ok)
  local shown = nil
  local running, here = 0, 0
  local only, only_here = nil, nil
  for _, agent in ipairs(list) do
    if agent.block_id == target_block then
      shown = agent
    end
    if agent.claude then
      running = running + 1
      only = agent
      if agent.same_tab then
        here = here + 1
        only_here = agent
      end
    end
  end
  -- No target: show the Claude that target.resolve would pick:
  -- the only one in this tab, else the only one in the session.
  if shown == nil then
    if here == 1 then
      shown = only_here
    elseif running == 1 then
      shown = only
    end
  end
  -- `?` when the stream is down and the poll failed (or the stream stopped for
  -- good). The cached state may be stale then.
  local stale = watch_state == "stopped" or (watch_state == "down" and poll_ok ~= true)
  if shown == nil then
    if running >= 2 then
      return {
        text = ("claude: %d agents%s"):format(running, stale and " ?" or ""),
        hl = stale and HL.down or "Comment",
      }
    end
    if stale then
      return { text = "claude: ?", hl = HL.down }
    end
    return { text = "claude: none", hl = HL.none }
  end
  if stale then
    return { text = ("claude: %s ?"):format(shown.name), hl = HL.down }
  end
  return { text = ("claude: %s %s"):format(shown.name, shown.shown), hl = HL[shown.shown] or "Comment" }
end

---The badge now, from the caches.
---@return RexBridgeBadge
function M.current()
  local t = target.get()
  local watch_state, poll_ok = watch.status()
  return M.badge(agents.list(), t and t.block_id or nil, watch_state, poll_ok)
end

---Shown only inside Rex.
---@return boolean
function M.visible()
  return rex.is_configured()
end

---@return string
function M.text()
  if not M.visible() then
    return ""
  end
  return M.current().text
end

---@return string
function M.hl()
  if not M.visible() then
    return "Comment"
  end
  return M.current().hl
end

---The lualine component (the README's spec inserts it into lualine_x).
---@return table
function M.component()
  return {
    function()
      return M.text()
    end,
    cond = M.visible,
    color = function()
      return M.hl()
    end,
  }
end

local function redraw_now()
  last_refresh_ms = vim.uv.now()
  local lualine = package.loaded["lualine"]
  if type(lualine) == "table" and type(lualine.refresh) == "function" then
    local ok, err = pcall(lualine.refresh, { place = { "statusline" } })
    if not ok then
      log.error("statusline: lualine.refresh failed", { err = tostring(err) })
    end
    return
  end
  local ok, err = pcall(vim.cmd.redrawstatus)
  if not ok then
    log.error("statusline: redrawstatus failed", { err = tostring(err) })
  end
end

---Ask for a redraw. At most one per REFRESH_MS; a request inside the window runs
---once at its end.
function M.request_refresh()
  if refresh_pending then
    return
  end
  local wait = M.REFRESH_MS - (vim.uv.now() - last_refresh_ms)
  if wait <= 0 then
    redraw_now()
    return
  end
  refresh_pending = true
  vim.defer_fn(function()
    refresh_pending = false
    redraw_now()
  end, wait)
end

---For tests.
function M._reset()
  last_refresh_ms = 0
  refresh_pending = false
end

return M
