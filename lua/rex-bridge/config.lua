-- rex-bridge.config: defaults and validation.
--
-- resolve(opts) never raises. It returns the merged config, or nil plus a list of
-- human-readable errors. Unknown keys are errors, so a typo in the user's spec is
-- reported instead of silently ignored.

---@alias RexBridgeLogLevel "debug"|"info"|"warn"|"error"
---@alias RexBridgeRefStyle "at_range"|"at_file_plus_lines"|"plain"

---@class RexBridgeConfig
---@field log_level RexBridgeLogLevel  minimum level written to the log file
---@field lock_stale_ms integer        a lock file older than this is stale (default 5 s)
---@field ref_style RexBridgeRefStyle  reference form for sends
---@field keymaps boolean|RexBridgeKeymapsConfig  true: default keys; false: none; table: keys under its prefix

---@class RexBridgeKeymapsConfig
---@field prefix string  the keys are prefix .. "a", prefix .. "s", ... (default "<leader>a")

---@class RexBridgeConfigRule
---@field kind "enum"|"positive_integer"|"boolean"|"keymaps"
---@field values? string[]  allowed values for kind == "enum"
---@field max? integer      upper bound for kind == "positive_integer"

local M = {}

M.DEFAULT_KEYMAP_PREFIX = "<leader>a"

---@type RexBridgeConfig
M.defaults = {
  log_level = "info",
  lock_stale_ms = 5000,
  ref_style = "at_range",
  keymaps = true,
}

---@type table<string, RexBridgeConfigRule>
local RULES = {
  log_level = { kind = "enum", values = { "debug", "info", "warn", "error" } },
  -- The max also rejects math.huge (floor(math.huge) == math.huge), which would make
  -- a leftover lock never stale and every later send report busy forever.
  lock_stale_ms = { kind = "positive_integer", max = 60000 },
  ref_style = { kind = "enum", values = { "at_range", "at_file_plus_lines", "plain" } },
  keymaps = { kind = "keymaps" },
}

-- The keys a `keymaps = { ... }` table may hold.
local KEYMAPS_TABLE_KEYS = { prefix = true }

---@param values string[]
---@param value unknown
---@return boolean
local function contains(values, value)
  for _, v in ipairs(values) do
    if v == value then
      return true
    end
  end
  return false
end

---Check the keymaps option: true, false or { prefix = "<non-empty string>" }.
---Returns the first problem only, like the other rules.
---@param key string
---@param value unknown
---@return string|nil err
local function check_keymaps(key, value)
  if type(value) == "boolean" then
    return nil
  end
  if type(value) ~= "table" then
    return ("%s: expected true, false or a table { prefix = string }, got %s"):format(key, vim.inspect(value))
  end
  local fields = vim.tbl_keys(value)
  table.sort(fields, function(a, b)
    return tostring(a) < tostring(b)
  end)
  for _, field in ipairs(fields) do
    if not KEYMAPS_TABLE_KEYS[field] then
      return ("%s.%s: unknown option"):format(key, tostring(field))
    end
  end
  if value.prefix ~= nil and (type(value.prefix) ~= "string" or value.prefix == "") then
    return ("%s.prefix: expected a non-empty string, got %s"):format(key, vim.inspect(value.prefix))
  end
  return nil
end

---@param key string
---@param value unknown
---@param rule RexBridgeConfigRule
---@return string|nil err
local function check_value(key, value, rule)
  if rule.kind == "enum" then
    if type(value) ~= "string" or not contains(rule.values, value) then
      return ("%s: expected one of %s, got %s"):format(key, table.concat(rule.values, "|"), vim.inspect(value))
    end
    return nil
  end
  if rule.kind == "positive_integer" then
    if type(value) ~= "number" or value <= 0 or math.floor(value) ~= value then
      return ("%s: expected a positive integer, got %s"):format(key, vim.inspect(value))
    end
    if rule.max ~= nil and value > rule.max then
      return ("%s: expected at most %d, got %s"):format(key, rule.max, vim.inspect(value))
    end
    return nil
  end
  if rule.kind == "boolean" then
    if type(value) ~= "boolean" then
      return ("%s: expected true or false, got %s"):format(key, vim.inspect(value))
    end
    return nil
  end
  if rule.kind == "keymaps" then
    return check_keymaps(key, value)
  end
  return ("%s: internal error, unknown rule kind %s"):format(key, tostring(rule.kind))
end

---Validate user options and merge them over the defaults.
---@param opts table|nil
---@return RexBridgeConfig|nil config
---@return string[] errors  empty when config is not nil
function M.resolve(opts)
  if opts == nil then
    opts = {}
  end
  if type(opts) ~= "table" then
    return nil, { ("opts: expected a table, got %s"):format(type(opts)) }
  end

  local errors = {}
  local keys = vim.tbl_keys(opts)
  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)
  for _, key in ipairs(keys) do
    local rule = RULES[key]
    if rule == nil then
      table.insert(errors, ("%s: unknown option"):format(tostring(key)))
    else
      local err = check_value(key, opts[key], rule)
      if err then
        table.insert(errors, err)
      end
    end
  end

  if #errors > 0 then
    return nil, errors
  end
  local cfg = vim.tbl_extend("force", vim.deepcopy(M.defaults), opts)
  if type(cfg.keymaps) == "table" then
    -- tbl_extend above is shallow: fill the table's own defaults here.
    cfg.keymaps = vim.tbl_extend("force", { prefix = M.DEFAULT_KEYMAP_PREFIX }, cfg.keymaps)
  end
  return cfg, {}
end

---The prefix of the keys to set, or nil when the keys are off. Pure.
---@param keymaps boolean|RexBridgeKeymapsConfig  a resolved config's keymaps value
---@return string|nil prefix
function M.keymap_prefix(keymaps)
  if keymaps == true then
    return M.DEFAULT_KEYMAP_PREFIX
  end
  if type(keymaps) == "table" then
    return keymaps.prefix or M.DEFAULT_KEYMAP_PREFIX
  end
  return nil
end

return M
