-- rex-bridge.screen: read Claude's screen and parse its prompt box and footer.
--
-- parse() is pure and unit-tested. tail() is the one impure part: it turns a
-- `format` reply into the screen text, with one blob_read only when the reply was
-- cut (it has an `id`).
--
-- Layout of fullscreen Claude Code 2.1.337 (checked against Rex API revision 31;
-- structure only):
--
--   …conversation…
--   ──────────────────────── label ─      top rule, may hold a short label
--   ❯<U+00A0>draft text                   the prompt line: ❯ then NO-BREAK SPACE
--     more draft lines
--   ────────────────────────────────      bottom rule
--                                         blank
--     -- INSERT -- ⏵⏵ auto mode on · …    footer head: the vim mode label
--                                         blank
--     progress line …                     the footer grows with agents and tasks
--
-- Gotchas:
-- * A conversation line can also hold ≥ 20 U+2500 (a markdown rule, a table). So the
--   box is proven by the "❯" + U+00A0 line right after the top rule, never by the
--   rules alone. "❯" + ASCII space is a menu item or a transcript line, not the box.
-- * Only the footer BELOW the last rule is searched for the mode label, so a
--   conversation line saying "-- INSERT --" cannot fool the parser.
-- * The footer has 4 lines today and grows with agents and tasks: the limit is 12
--   lines, and only its first 2 non-empty lines hold the mode label.
-- * NORMAL under fullscreen shows no label (not yet checked against a real Claude
--   Code; may need adjusting); VISUAL shows "-- VISUAL --" / "-- VISUAL LINE --".

local rex = require("rex-bridge.rex")

---@alias RexBridgeScreenMode "insert"|"normal"|"visual"|"other"|"dialog"|"unknown"

---@class RexBridgeScreenParse
---@field mode RexBridgeScreenMode
---@field draft? string    the prompt box text, normalized (normalize_draft); nil when no box
---@field label? string    the footer mode label for "visual"/"other" (e.g. "VISUAL LINE")
---@field reason? string   why "dialog" or "unknown"

local M = {}

M.H = "\226\148\128" -- U+2500 BOX DRAWINGS LIGHT HORIZONTAL (─)
M.NBSP = "\194\160" -- U+00A0, Claude puts it after ❯
M.PROMPT = "\226\157\175" -- U+276F (❯)
M.RULE_MIN = 20 -- ≥ 20 U+2500 at the ends of a rule
M.LABEL_MAX = 30 -- a rule's label has at most 30 characters
M.FOOTER_MAX = 12 -- at most this many lines below the bottom rule
M.HEAD_LINES = 2 -- the mode label is in the first 2 non-empty footer lines

-- Tail read for a cut `format` reply (see tail()).
M.TAIL_BYTES = 16384
M.TAIL_MAX_BYTES = 32768

---Is this line a rule: ≥ 20 U+2500 at its two ends, with an optional short label
---between them? Pure.
---@param line string
---@return boolean
function M.is_rule(line)
  local s = vim.trim(line)
  local n, i, j = 0, 1, #s
  while s:sub(i, i + 2) == M.H do
    n = n + 1
    i = i + 3
  end
  if i == 1 then
    return false -- must start with ─
  end
  while j - 2 >= i and s:sub(j - 2, j) == M.H do
    n = n + 1
    j = j - 3
  end
  local mid = s:sub(i, j)
  if n < M.RULE_MIN then
    return false
  end
  if mid == "" then
    return true
  end
  -- A label must sit between rule characters on both sides (j < #s: the line ends
  -- with ─) and be short.
  return j < #s and vim.fn.strchars(mid) <= M.LABEL_MAX
end

---Normalize the prompt box lines to the draft text: drop "❯" and the space or
---NBSP after it, turn NBSP into spaces, trim the end of each line, drop empty lines at
---the end. Two drafts are the same when their normalized texts are equal. Pure.
---@param lines string[]  the lines between the two rules
---@return string
function M.normalize_draft(lines)
  local out = {}
  for i, line in ipairs(lines) do
    local s = line
    if i == 1 then
      local p = #M.PROMPT
      if s:sub(1, p) == M.PROMPT then
        s = s:sub(p + 1)
        if s:sub(1, #M.NBSP) == M.NBSP then
          s = s:sub(#M.NBSP + 1)
        elseif s:sub(1, 1) == " " then
          s = s:sub(2)
        end
      end
    end
    s = s:gsub(M.NBSP, " "):gsub("%s+$", "")
    table.insert(out, s)
  end
  while #out > 0 and out[#out] == "" do
    table.remove(out)
  end
  return table.concat(out, "\n")
end

---Are two drafts the same text (both already normalized)? Pure.
---@param a string|nil
---@param b string|nil
---@return boolean
function M.same_draft(a, b)
  return a ~= nil and b ~= nil and a == b
end

---@param lines string[]
---@return integer[] rules  line numbers of the last two rules, bottom first
local function last_two_rules(lines)
  local rules = {}
  for i = #lines, 1, -1 do
    if M.is_rule(lines[i]) then
      table.insert(rules, i)
      if #rules == 2 then
        break
      end
    end
  end
  return rules
end

---Parse a screen text (the `format` text of Claude's pane). Pure.
---@param text string
---@return RexBridgeScreenParse
function M.parse(text)
  if type(text) ~= "string" then
    return { mode = "unknown", reason = "no screen text" }
  end
  local lines = vim.split(text, "\n", { plain = true })
  for i, line in ipairs(lines) do
    lines[i] = line:gsub("\r$", "")
  end
  while #lines > 0 and lines[#lines]:match("^%s*$") do
    table.remove(lines)
  end
  local rules = last_two_rules(lines)
  if #rules < 2 then
    return { mode = "unknown", reason = "prompt box not found" }
  end
  local bottom, top = rules[1], rules[2]
  local first = vim.trim(lines[top + 1] or "")
  -- Strict on purpose (see the header): the prompt line is "❯" + U+00A0. Any
  -- other line under the top rule means a permission dialog, a menu, or a conversation
  -- rule above a dialog that has no rules of its own. That includes a menu's selected
  -- item "❯ 1. …" and a transcript line "❯ fix the bug" (both ❯ + ASCII space).
  -- vim.trim keeps the NBSP: Lua's %s does not match its bytes.
  if first:sub(1, #M.PROMPT + #M.NBSP) ~= M.PROMPT .. M.NBSP or top + 1 >= bottom then
    return { mode = "dialog", reason = "no ❯ prompt line under the top rule (a dialog or menu?)" }
  end
  if #lines - bottom > M.FOOTER_MAX then
    return { mode = "unknown", reason = ("footer too tall (%d lines)"):format(#lines - bottom) }
  end
  local box = {}
  for i = top + 1, bottom - 1 do
    table.insert(box, i == top + 1 and first or lines[i])
  end
  local draft = M.normalize_draft(box)
  local head = {}
  for i = bottom + 1, #lines do
    if lines[i]:match("%S") then
      table.insert(head, lines[i])
      if #head == M.HEAD_LINES then
        break
      end
    end
  end
  local footer = table.concat(head, "\n")
  if footer:find("-- INSERT --", 1, true) then
    return { mode = "insert", draft = draft }
  end
  local label = footer:match("%-%- (%u[%u ]*) %-%-")
  if label ~= nil then
    label = vim.trim(label)
    if label:match("^VISUAL") then
      return { mode = "visual", label = label, draft = draft }
    end
    return { mode = "other", label = label, draft = draft }
  end
  return { mode = "normal", draft = draft }
end

---Drop the first line of a tail read: it can start in the middle of a line. Pure.
---@param data string
---@return string
function M.drop_partial_first_line(data)
  local nl = data:find("\n", 1, true)
  if nl == nil then
    return data
  end
  return data:sub(nl + 1)
end

---The screen text from a `format` reply. A reply
---without `id` holds the whole output: used as is (the normal case with fullscreen
---Claude). A reply with `id` was cut: read the tail with blob_read and THAT id
---(never without an id: that reads the newest result of anything).
---@param block_id string
---@param fmt table|nil  the format reply
---@param cb fun(text: string|nil, err: RexBridgeRexError|nil)
function M.tail(block_id, fmt, cb)
  if type(fmt) ~= "table" or type(fmt.content) ~= "string" then
    vim.schedule(function()
      cb(nil, { code = "bad_reply", msg = "format reply has no content" })
    end)
    return
  end
  if fmt.id == nil then
    vim.schedule(function()
      cb(fmt.content, nil)
    end)
    return
  end
  local total = type(fmt.total) == "number" and fmt.total or #fmt.content
  local offset = math.max(0, total - M.TAIL_BYTES)
  rex.block(block_id, "blob_read", { id = fmt.id, offset = offset, max_bytes = M.TAIL_MAX_BYTES }, function(blob, err)
    if err ~= nil then
      cb(nil, err)
      return
    end
    if type(blob) ~= "table" or type(blob.data) ~= "string" then
      cb(nil, { code = "bad_reply", msg = "blob_read reply has no data" })
      return
    end
    cb(offset > 0 and M.drop_partial_first_line(blob.data) or blob.data, nil)
  end)
end

return M
