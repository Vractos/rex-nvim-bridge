-- Small Lua source scanner for tests/rex_module_spec.lua. Loaded with
-- dofile("tests/lua_source.lua"); not a spec file.
--
-- strip() removes comments (line and long-bracket) while keeping strings, so a ban
-- on "pcall(" in rex/rex_bridge.lua ignores comments but still sees code and string
-- literals. Line breaks are kept, so line numbers stay right.
-- calls_outside_functions() finds calls to a global name that are not inside any
-- function body, i.e. calls that run at load time.

local M = {}

---If src has a long bracket "[", "="*, "[" at position i, return the number of "=".
---@param src string
---@param i integer
---@return integer|nil
local function long_open(src, i)
  local eq = src:match("^%[(=*)%[", i)
  if eq == nil then
    return nil
  end
  return #eq
end

---Keep only the line breaks of text.
---@param text string
---@return string
local function only_newlines(text)
  return (text:gsub("[^\n]", ""))
end

---@param text string
---@return string
local function blank(text)
  return (text:gsub("[^\n]", " "))
end

---Position of the end of a long bracket body that starts at i (just after "[=*[").
---@param src string
---@param from integer
---@param level integer
---@return integer close_end  index of the last "]" of the closing bracket
local function long_close(src, from, level)
  local close = "]" .. ("="):rep(level) .. "]"
  local e = src:find(close, from, true)
  if e == nil then
    error(("unfinished long bracket opened before byte %d"):format(from))
  end
  return e + #close - 1
end

---Index of the closing quote of a short string that opens at i.
---@param src string
---@param i integer
---@return integer
local function short_string_end(src, i)
  local quote = src:sub(i, i)
  local j = i + 1
  while j <= #src do
    local c = src:sub(j, j)
    if c == "\\" then
      j = j + 2
    elseif c == quote then
      return j
    elseif c == "\n" then
      error(("unfinished string at byte %d"):format(i))
    else
      j = j + 1
    end
  end
  error(("unfinished string at byte %d"):format(i))
end

---@class LuaSourceStripOpts
---@field blank_strings? boolean  replace the contents of string literals by spaces

---Remove comments from Lua source. Raises on an unfinished string or comment.
---@param src string
---@param opts? LuaSourceStripOpts
---@return string
function M.strip(src, opts)
  local blank_strings = opts ~= nil and opts.blank_strings == true
  local out = {}
  local i = 1
  local n = #src
  while i <= n do
    local c = src:sub(i, i)
    if c == "-" and src:sub(i + 1, i + 1) == "-" then
      local level = long_open(src, i + 2)
      if level ~= nil then
        local e = long_close(src, i + 4 + level, level)
        table.insert(out, only_newlines(src:sub(i, e)))
        i = e + 1
      else
        i = src:find("\n", i, true) or (n + 1) -- keep the line break itself
      end
    elseif c == '"' or c == "'" then
      local e = short_string_end(src, i)
      local body = src:sub(i + 1, e - 1)
      table.insert(out, c .. (blank_strings and blank(body) or body) .. c)
      i = e + 1
    elseif c == "[" and long_open(src, i) ~= nil then
      local level = long_open(src, i) --[[@as integer]]
      local body_start = i + 2 + level
      local e = long_close(src, body_start, level)
      local text = src:sub(i, e)
      table.insert(out, blank_strings and blank(text) or text)
      i = e + 1
    else
      table.insert(out, c)
      i = i + 1
    end
  end
  return table.concat(out)
end

-- Words that open a block closed by `end` (or `until` for repeat). `for` and
-- `while` are covered by their `do`.
local OPENERS = { ["function"] = true, ["do"] = true, ["if"] = true, ["repeat"] = true }
local CLOSERS = { ["end"] = true, ["until"] = true }

---Line numbers of calls `name(...)`, `name "..."` or `name {...}` that are not inside
---any function body. Field and method calls (`x.name(`, `x:name(`) are ignored.
---@param src string
---@param name string
---@return integer[]
function M.calls_outside_functions(src, name)
  local code = M.strip(src, { blank_strings = true })
  local stack = {}
  local function_depth = 0
  local hits = {}
  local line = 1
  local pos = 1
  while true do
    local s, e = code:find("[%a_][%w_]*", pos)
    if s == nil then
      break
    end
    local _, newlines = code:sub(pos, s - 1):gsub("\n", "")
    line = line + newlines
    local word = code:sub(s, e)
    local before = s > 1 and code:sub(s - 1, s - 1) or ""
    if before ~= "." and before ~= ":" then
      if OPENERS[word] then
        table.insert(stack, word)
        if word == "function" then
          function_depth = function_depth + 1
        end
      elseif CLOSERS[word] then
        local top = table.remove(stack)
        if top == nil then
          error(("unbalanced %q at line %d"):format(word, line))
        end
        if top == "function" then
          function_depth = function_depth - 1
        end
      elseif word == name and function_depth == 0 and code:find("^%s*[%(\"'{]", e + 1) then
        table.insert(hits, line)
      end
    end
    pos = e + 1
  end
  if #stack > 0 then
    error(("%d unclosed block(s) at end of source"):format(#stack))
  end
  return hits
end

return M
