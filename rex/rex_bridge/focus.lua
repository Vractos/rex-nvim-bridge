-- rex_bridge/focus.lua: the bridge_focus action, the one path the bridge uses to
-- focus a block (jump to Claude). Neovim's <leader>aj runs it as
--   rex do --json -s "$REX_BLOCK" -b "$REX_BLOCK" bridge_focus --args '{"block":"block:…"}'
--
-- Every gotcha at the top of rex/rex_bridge.lua applies here:
-- * Nothing that waits (rex.session.*) is wrapped in a protected call, and nothing
--   loops. Every rex.* call returns nil, err on failure; each result is checked.
-- * Inside a config action rex.session.* calls use the action's own session, so no
--   session_id is passed.
-- * No zoom code: the server keeps a tiled zoom behind floats.
-- * Declared args are typed; a required arg is NOT enforced by Rex on rev 31, so
--   the block arg is checked here.
-- * No key binds: this file only defines what the action does.
--
-- session.focus_block restores a minimized layer, raises it and switches tab when
-- needed. A block of another session gives "not found in any window" (both checked
-- against Rex API revision 31); the view lookup below answers that case
-- as {action = "gone"} instead of an error, so Neovim can clear its target.

local F = {}

---@class RexBridgeFocusCore  the parts of rex_bridge.lua this file uses
---@field log fun(level: string, message: string): string|nil, string|nil

---@class RexBridgeFocusArgs
---@field block? string

---@class RexBridgeFocusPlace
---@field window_id string
---@field layer_id string
---@field minimized boolean

---Declared args for rex.action.
F.ARGS = { block = "string" }

---Find a block in session.view. Pure (unit-tested without a server).
---@param view table
---@param block_id string
---@return RexBridgeFocusPlace|nil
function F.find(view, block_id)
  for _, window in ipairs(view.windows or {}) do
    for _, layer in ipairs(window.layers or {}) do
      for _, block in ipairs(layer.blocks or {}) do
        if block.block_id == block_id then
          return {
            window_id = window.window_id,
            layer_id = layer.layer_id,
            minimized = layer.state == "minimized",
          }
        end
      end
    end
  end
  return nil
end

---Check the args (Rex does not enforce required args on rev 31).
---@param args RexBridgeFocusArgs
---@return string|nil err
function F.check_args(args)
  local block = args and args.block
  if type(block) ~= "string" or not block:match("^block:[%w%-]+$") then
    return "block is required (a block id, block:…)"
  end
  return nil
end

---@param core RexBridgeFocusCore
---@return { args: table<string, string>, run: fun(ctx: table, args: RexBridgeFocusArgs): table }
function F.new(core)
  ---Log, then fail the action with the message (the caller gets it; the log keeps
  ---it). A failed log write is added to the message.
  ---@param msg string
  local function fail(msg)
    local _, log_err = core.log("error", "bridge_focus: " .. msg)
    if log_err ~= nil then
      msg = msg .. " (also failed to log it: " .. log_err .. ")"
    end
    error("bridge_focus: " .. msg, 0)
  end

  ---@param _ table  ctx: not needed, the block to focus is an arg
  ---@param args RexBridgeFocusArgs
  ---@return table
  local function run(_, args)
    local arg_err = F.check_args(args)
    if arg_err ~= nil then
      fail(arg_err)
    end
    local view, view_err = rex.session.view({})
    if view == nil then
      fail("session.view failed: " .. tostring(view_err))
    end
    local place = F.find(view, args.block)
    if place == nil then
      return { action = "gone", block_id = args.block, reason = "the block is not in this session" }
    end
    local r, focus_err = rex.session.focus_block({ block_id = args.block })
    if r == nil then
      fail("focus_block failed: " .. tostring(focus_err))
    end
    return {
      action = "focused",
      block_id = args.block,
      window_id = place.window_id,
      restored = place.minimized,
    }
  end

  return { args = F.ARGS, run = run }
end

return F
