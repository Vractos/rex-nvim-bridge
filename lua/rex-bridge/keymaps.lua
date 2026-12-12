-- rex-bridge.keymaps: the <Plug>(RexBridge*) mappings and the default keys under a
-- prefix (<leader>a unless the user picks another), set by setup() only inside Rex.
-- which-key group name "agent" when which-key is present.
--
-- * The <Plug> mappings are always set inside Rex, so users can bind their own keys
--   even with `keymaps = false`. They are ours by name and are simply (re)defined.
-- * Only the documented keys under the prefix are touched. A key that is already
--   mapped by someone else is left alone (logged, listed by :RexBridge status).
-- * which-key is never required here: requiring it would load it early through
--   lazy.nvim. The group is added once which-key is loaded (lazy's User LazyLoad).

local log = require("rex-bridge.log")

---@class RexBridgeKeySpec
---@field suffix string   the default key is prefix .. suffix ("s" -> <leader>as)
---@field plug string     the <Plug> name without brackets ("RexBridgePick")
---@field modes string[]
---@field desc string
---@field fn fun()

---@class RexBridgeKeyResult
---@field set string[]       "n <leader>as", ...
---@field skipped string[]   already mapped by someone else

---@class RexBridgeOwnMapping
---@field mode string
---@field lhs string
---@field fn fun()

local M = {}

M.GROUP_NAME = "agent"
-- lazy.nvim's plugin name for which-key (its User LazyLoad data).
local WHICH_KEY_PLUGIN = "which-key.nvim"

---@type RexBridgeOwnMapping[]  the default keys apply() set
local mine = {}
---@type RexBridgeOwnMapping[]  the <Plug> mappings apply() set
local plugs = {}
---@type integer|nil
local lazyload_autocmd = nil
---@type string|nil  the which-key group lhs (the prefix) of the last apply()
local group_lhs = nil

---The <Plug> lhs for a name: "RexBridgeSend" -> "<Plug>(RexBridgeSend)". Pure.
---@param name string
---@return string
function M.plug_lhs(name)
  return "<Plug>(" .. name .. ")"
end

---Is there a global mapping at lhs in mode? clear() ran first, so it is not ours.
---maparg(…, true) reports the mapping that applies in the current buffer; a
---buffer-local one (buffer == 1) is not a conflict for a global key.
---@param mode string
---@param lhs string
---@return boolean
local function taken(mode, lhs)
  local info = vim.fn.maparg(lhs, mode, false, true)
  if type(info) ~= "table" or next(info) == nil then
    return false
  end
  if info.buffer == 1 then
    return false
  end
  return true
end

---Is the global mapping at lhs still the one apply() set? Someone (e.g. the user's
---keymaps.lua, loaded by LazyVim at VeryLazy) may have replaced it since.
---@param m RexBridgeOwnMapping
---@return boolean
local function still_mine(m)
  local info = vim.fn.maparg(m.lhs, m.mode, false, true)
  return type(info) == "table" and info.buffer ~= 1 and rawequal(info.callback, m.fn)
end

---Remove the mappings in list that are still ours; a mapping someone else set
---since is kept.
---@param list RexBridgeOwnMapping[]
local function remove_mappings(list)
  for _, m in ipairs(list) do
    if still_mine(m) then
      local ok, err = pcall(vim.keymap.del, m.mode, m.lhs)
      if not ok then
        log.debug("keymaps: could not remove a key", { mode = m.mode, lhs = m.lhs, err = tostring(err) })
      end
    else
      log.debug("keymaps: key was remapped by someone else; left alone", { mode = m.mode, lhs = m.lhs })
    end
  end
end

---Remove what a previous apply() set: the <Plug> mappings, the keys and the
---pending which-key autocmd.
function M.clear()
  remove_mappings(mine)
  mine = {}
  remove_mappings(plugs)
  plugs = {}
  group_lhs = nil
  if lazyload_autocmd ~= nil then
    local ok, err = pcall(vim.api.nvim_del_autocmd, lazyload_autocmd)
    if not ok then
      log.debug("keymaps: LazyLoad autocmd already gone", { err = tostring(err) })
    end
    lazyload_autocmd = nil
  end
end

---@return boolean added
local function add_group()
  local wk = package.loaded["which-key"]
  if type(wk) ~= "table" or type(wk.add) ~= "function" then
    return false
  end
  if group_lhs == nil then
    return true -- cleared meanwhile: nothing to name
  end
  local ok, err = pcall(wk.add, { { group_lhs, group = M.GROUP_NAME, mode = { "n", "x" } } })
  if not ok then
    log.warn("keymaps: which-key add failed", { err = tostring(err) })
  end
  return true
end

---Name the which-key group at prefix now, or when which-key loads.
---@param prefix string
local function name_group(prefix)
  group_lhs = prefix
  if add_group() then
    return
  end
  lazyload_autocmd = vim.api.nvim_create_autocmd("User", {
    pattern = "LazyLoad",
    callback = function(ev)
      if ev.data == WHICH_KEY_PLUGIN then
        add_group()
        lazyload_autocmd = nil
        return true -- delete this autocmd
      end
    end,
  })
end

---Define the <Plug> mappings of specs.
---@param specs RexBridgeKeySpec[]
local function set_plugs(specs)
  for _, spec in ipairs(specs) do
    local lhs = M.plug_lhs(spec.plug)
    for _, mode in ipairs(spec.modes) do
      vim.keymap.set(mode, lhs, spec.fn, { desc = spec.desc, silent = true })
      table.insert(plugs, { mode = mode, lhs = lhs, fn = spec.fn })
    end
  end
end

---Set the default keys of specs under prefix; a key someone else mapped is skipped.
---@param specs RexBridgeKeySpec[]
---@param prefix string
---@return RexBridgeKeyResult
local function set_keys(specs, prefix)
  local result = { set = {}, skipped = {} }
  for _, spec in ipairs(specs) do
    local lhs = prefix .. spec.suffix
    for _, mode in ipairs(spec.modes) do
      local name = mode .. " " .. lhs
      if taken(mode, lhs) then
        table.insert(result.skipped, name)
      else
        vim.keymap.set(mode, lhs, spec.fn, { desc = spec.desc, silent = true })
        table.insert(mine, { mode = mode, lhs = lhs, fn = spec.fn })
        table.insert(result.set, name)
      end
    end
  end
  return result
end

---Set the <Plug> mappings and, when prefix is given, the default keys under it.
---A second call first removes what the first set.
---@param specs RexBridgeKeySpec[]
---@param prefix string|nil  nil: only the <Plug> mappings (keymaps = false)
---@return RexBridgeKeyResult|nil  nil when no default keys were asked for
function M.apply(specs, prefix)
  M.clear()
  set_plugs(specs)
  if prefix == nil then
    return nil
  end
  local result = set_keys(specs, prefix)
  if #result.skipped > 0 then
    log.warn("keymaps: keys already mapped elsewhere were left alone", { skipped = result.skipped })
  end
  -- A which-key group with no key of ours under it would only be an empty entry.
  if #result.set > 0 then
    name_group(prefix)
  end
  return result
end

return M
