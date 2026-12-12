-- rex-bridge.jump: `<leader>aj`, jump to Claude.
--
-- One focus path: the Rex action bridge_focus (rex/rex_bridge/
-- focus.lua). It calls session.focus_block, which restores a minimized layer, raises
-- it and switches tab if needed. No zoom handling: the server keeps zoom.
--
-- "Back to Neovim" is not handled here: Claude takes every terminal key, so it has to
-- be a Rex key. TODO(roadmap): Cmd+I from a Claude other than the floating panel (Rex
-- action bridge_back) will provide it.

local log = require("rex-bridge.log")
local picker = require("rex-bridge.picker")
local rex = require("rex-bridge.rex")
local target = require("rex-bridge.target")

---@class RexBridgeFocusReply  what bridge_focus returns (rex/rex_bridge/focus.lua)
---@field action "focused"|"gone"
---@field block_id string
---@field window_id? string
---@field reason? string

---@alias RexBridgeFocusOutcome "focused"|"gone"|"error"

local M = {}

M.ACTION = "bridge_focus"
-- bridge_focus makes two server calls; a hung rex must not hold the callback 35 s.
M.TIMEOUT_MS = 5000

-- What `rex do` prints for an action nobody defined (checked against Rex API
-- revision 31 on a scratch server; same text health.lua matches for bridge_status).
local NO_ACTION = 'no action named "' .. M.ACTION .. '"'

---Turn a bridge_focus answer into an outcome and a message. Pure.
---@param reply unknown
---@param err RexBridgeRexError|nil
---@return RexBridgeFocusOutcome outcome
---@return string|nil msg  for the user, when not focused
function M.outcome(reply, err)
  if err ~= nil then
    local text = err.msg or ""
    if text:find(NO_ACTION, 1, true) then
      return "error",
        "Rex has no bridge_focus action yet: run `rex config reload` to load the new Rex module (README.md)"
    end
    if err.code == "target_gone" then
      return "error", "this Neovim's Rex pane or its session is gone"
    end
    return "error", ("bridge_focus failed (%s): %s"):format(tostring(err.code), text)
  end
  if type(reply) ~= "table" then
    return "error", "bridge_focus gave an unexpected reply: " .. vim.inspect(reply)
  end
  if reply.action == "focused" then
    return "focused", nil
  end
  if reply.action == "gone" then
    return "gone", "that pane is gone"
  end
  return "error", "bridge_focus gave an unexpected reply: " .. vim.inspect(reply)
end

---Focus a block through bridge_focus. cb(outcome) after the user was told about
---anything other than "focused".
---@param block_id string
---@param name string   for messages
---@param cb? fun(outcome: RexBridgeFocusOutcome)
function M.focus_block(block_id, name, cb)
  rex.do_action(M.ACTION, { block = block_id }, function(reply, err)
    local outcome, msg = M.outcome(reply, err)
    if outcome == "gone" then
      log.notify("warn", ("%s pane is gone"):format(name))
    elseif outcome == "error" then
      log.notify("error", msg or "bridge_focus failed")
    else
      log.debug("jump: focused", { block = block_id })
    end
    if cb ~= nil then
      cb(outcome)
    end
  end, { process_timeout_ms = M.TIMEOUT_MS })
end

---Focus the target; a gone pane clears it.
---@param t RexBridgeTarget
local function focus_target(t)
  local name = t.label ~= "" and t.label or "the Claude"
  M.focus_block(t.block_id, name, function(outcome)
    if outcome == "gone" then
      -- Only if the user did not pick another target meanwhile.
      target.clear_if_current(t, "bridge_focus: pane gone")
    end
  end)
end

---`<leader>aj`: resolve the target (validate, auto-pick, or the picker), then jump.
function M.to_target()
  target.resolve(function(t, outcome, err)
    if outcome == "ok" and t ~= nil then
      focus_target(t)
      return
    end
    if outcome == "pick" then
      picker.open({
        on_choose = focus_target,
        on_go = function(agent)
          M.focus_block(agent.block_id, agent.name)
        end,
      })
      return
    end
    if outcome == "none" then
      log.notify("info", "No Claude runs in this Rex session")
      return
    end
    log.notify("error", ("cannot find a Claude (%s): %s"):format(err and err.code or "?", err and err.msg or "?"))
  end, { purpose = "jump" })
end

---`<leader>as`: the picker; `g` jumps through bridge_focus.
function M.pick()
  picker.open({
    on_go = function(agent)
      M.focus_block(agent.block_id, agent.name)
    end,
  })
end

return M
