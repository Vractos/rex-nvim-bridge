-- rex-bridge: define :RexBridge at startup, so `:RexBridge status` works before
-- setup() runs (it then says that setup() has not run).
--
-- This file never calls setup() and starts no process. The command's code is loaded
-- on first use. setup() creates the command again (command.create), which replaces
-- this definition.

if vim.g.loaded_rex_bridge == 1 then
  return
end
vim.g.loaded_rex_bridge = 1

-- setup() ran before this file (e.g. from an init.lua that calls it directly).
if vim.fn.exists(":RexBridge") == 2 then
  return
end

vim.api.nvim_create_user_command("RexBridge", function(cmd)
  require("rex-bridge.command").run(vim.trim(cmd.args or ""))
end, {
  nargs = "?",
  desc = "rex-bridge: status, pick, jump, check, retry, yank",
  complete = function(arg_lead)
    return require("rex-bridge.command").complete(arg_lead)
  end,
})
