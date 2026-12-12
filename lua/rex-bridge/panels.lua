-- rex-bridge.panels: show a bridge panel from Neovim (e.g. Lazygit on `<leader>gg`).
--
-- Inside Rex: the Rex action `bridge_panel name=<name> op=show cwd=<root>`, async,
-- through rex.lua (the one panel API). Outside Rex: Lazygit opens with
-- Snacks.lazygit({ cwd = root }), as LazyVim does without the bridge; other panels
-- need Rex.
--
-- Hiding is `q` in Lazygit or Cmd+L, never from here.

local log = require("rex-bridge.log")
local rex = require("rex-bridge.rex")

---@alias RexBridgePanelName "lazygit"|"claude"|"shell"

---@class RexBridgePanelReply  what bridge_panel returns (rex/rex_bridge/panel.lua)
---@field action string        created, shown, focused, busy, exists, ...
---@field layer_id? string
---@field block_id? string

local M = {}

M.ACTION = "bridge_panel"

---@type table<string, boolean>
M.NAMES = { lazygit = true, claude = true, shell = true }

---The project root for a new panel: the git root of the current buffer's directory,
---else of the cwd, else the cwd. vim.fs.root also matches a `.git` file (worktrees).
---@return string
function M.root()
  local cwd = vim.fn.getcwd()
  local name = vim.api.nvim_buf_get_name(0)
  local start = cwd
  if name ~= "" and vim.bo.buftype == "" then
    start = vim.fs.dirname(vim.fn.fnamemodify(name, ":p"))
  end
  return vim.fs.root(start, ".git") or vim.fs.root(cwd, ".git") or cwd
end

---@param name string
---@param reply unknown
local function report_reply(name, reply)
  if type(reply) ~= "table" or type(reply.action) ~= "string" then
    log.notify("error", ("%s %s: unexpected reply %s"):format(M.ACTION, name, vim.inspect(reply)))
    return
  end
  if reply.action == "busy" then
    log.notify("info", ("the %s panel is being created; try again in a moment"):format(name))
    return
  end
  log.debug(M.ACTION .. " done", { name = name, action = reply.action, layer_id = reply.layer_id })
end

---Outside Rex: Lazygit through Snacks, as LazyVim does without the bridge.
---@param name string
---@param root string
local function show_outside_rex(name, root)
  if name ~= "lazygit" then
    log.notify("warn", ("the %s panel needs Rex (REX_BLOCK is not set or rex is not on PATH)"):format(name))
    return
  end
  local snacks = rawget(_G, "Snacks")
  if type(snacks) ~= "table" or snacks.lazygit == nil then
    log.notify("warn", "not in Rex and Snacks.nvim is not loaded: cannot open Lazygit")
    return
  end
  local ok, err = pcall(snacks.lazygit, { cwd = root })
  if not ok then
    log.notify("error", "Snacks.lazygit failed: " .. tostring(err))
  end
end

---Show a panel: create it, or show and focus it (bridge_panel op=show).
---@param name RexBridgePanelName
function M.show(name)
  if type(name) ~= "string" or not M.NAMES[name] then
    log.notify("error", ("unknown panel %s (lazygit, claude or shell)"):format(vim.inspect(name)))
    return
  end
  local root = M.root()
  if not rex.is_configured() then
    show_outside_rex(name, root)
    return
  end
  rex.do_action(M.ACTION, { name = name, op = "show", cwd = root }, function(reply, err)
    if err ~= nil then
      log.notify("error", ("%s %s failed (%s): %s"):format(M.ACTION, name, err.code, err.msg))
      return
    end
    report_reply(name, reply)
  end)
end

return M
