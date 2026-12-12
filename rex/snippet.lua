-- >>> rex-nvim-bridge v0.1.0 (https://github.com/Vractos/rex-nvim-bridge)
-- Loads the Rex half of rex-nvim-bridge into the Rex server. Append this whole block
-- to ~/.config/rex/init.lua, then run `rex config reload`.
--
-- Undo: delete everything from the ">>>" line above to the "<<<" line at the end,
-- then run `rex config reload`. Nothing else is installed on the Rex side.
--
-- No error may escape this block: Rex marks the whole init.lua as failed when any
-- top-level code raises an error, and that would also turn off the rest of your
-- config. So all the loading runs inside one pcall. That pcall is safe here: it runs
-- once, while Rex loads the config, and nothing inside it waits on Rex. (Inside Rex
-- actions, code that waits must never run under pcall; the module follows that rule.)
--
-- If the module cannot load, the block defines a fallback "bridge_status" action that
-- fails with the load error, and `rex config check` / `rex config reload` print the
-- error as a warning on the rex.set line below. rex.log does nothing in a config.
do
  local home = os.getenv("HOME") or ""
  local repo = os.getenv("REX_NVIM_BRIDGE_DIR") or (home .. "/.local/share/nvim/lazy/rex-nvim-bridge") -- EDIT ME if you cloned the plugin elsewhere

  local ok, err = pcall(function()
    -- Check first, so a wrong path gives a clear message instead of a long
    -- "module not found" list.
    local probe = io.open(repo .. "/rex/rex_bridge.lua", "r")
    if probe == nil then
      error("rex-nvim-bridge not found at " .. repo .. " — set the path in this block", 0)
    end
    probe:close()
    package.path = repo .. "/rex/?.lua;" .. package.path
    require("rex_bridge").setup()
  end)
  if not ok then
    local msg = tostring(err):sub(1, 300)
    -- "rex_bridge.load_error" is not a Rex setting on purpose: Rex prints a
    -- non-fatal warning for an unknown key, which shows msg at reload time.
    pcall(rex.set, "rex_bridge.load_error", msg)
    pcall(rex.action, {
      name = "bridge_status",
      title = "Bridge: status",
      description = "rex-nvim-bridge failed to load; run this to see why.",
      run = function()
        error("rex_bridge failed to load: " .. msg, 0)
      end,
    })
  end
end
-- <<< rex-nvim-bridge
