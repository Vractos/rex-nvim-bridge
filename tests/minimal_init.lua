-- Minimal init for plenary busted runs (scripts/test.sh). No user config is loaded.
--
-- Tests must never write to the user's real state dir (~/.local/state/rex-nvim-bridge),
-- so REX_BRIDGE_STATE must point at a temp dir. scripts/test.sh sets it; a run without
-- it stops here.

local function fail(msg)
  io.stderr:write("minimal_init: " .. msg .. "\n")
  vim.cmd("cquit 1")
end

local state_dir = vim.env.REX_BRIDGE_STATE
if state_dir == nil or state_dir == "" then
  fail("REX_BRIDGE_STATE is not set; run scripts/test.sh")
  return
end
if state_dir:find(vim.env.HOME .. "/.local/state", 1, true) == 1 then
  fail("REX_BRIDGE_STATE points into ~/.local/state: " .. state_dir)
  return
end

local repo = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local plenary = vim.env.PLENARY_DIR or (vim.env.HOME .. "/.local/share/nvim/lazy/plenary.nvim")
if vim.fn.isdirectory(plenary) == 0 then
  fail("plenary.nvim not found at " .. plenary .. " (set PLENARY_DIR)")
  return
end

vim.opt.runtimepath:prepend(repo)
vim.opt.runtimepath:append(plenary)
vim.opt.swapfile = false
vim.opt.shadafile = "NONE"
vim.cmd("runtime plugin/plenary.vim")
