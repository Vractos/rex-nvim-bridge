-- lua/rex-bridge/screen.lua: the fullscreen Claude footer and draft parser
-- Samples are synthetic fullscreen frames shaped like Claude Code 2.1.337 (labelled
-- top rule, "❯" + U+00A0, footer of 4 lines).
-- TODO(roadmap): no recorded screen sample is in the repo yet; record a real
-- fullscreen NORMAL frame, plus a real INSERT and dialog frame, as test samples.

local screen = require("rex-bridge.screen")

local NBSP = "\194\160"
local P = "❯"

---@param n integer
---@return string
local function rule(n)
  return string.rep("─", n)
end

---@class FrameOpts
---@field draft? string[]   prompt box lines after "❯" + NBSP (first) / indented (rest)
---@field footer? string[]  lines below the bottom rule
---@field above? string[]   conversation lines above the box
---@field top? string       the top rule line

---A synthetic fullscreen frame.
---@param o FrameOpts|nil
---@return string
local function frame(o)
  o = o or {}
  local lines = { " Claude Code v2.1.337 (test)", "", "> an earlier conversation line", "" }
  vim.list_extend(lines, o.above or {})
  table.insert(lines, o.top or (rule(30) .. " api " .. rule(3)))
  local draft = o.draft or { "" }
  table.insert(lines, P .. NBSP .. draft[1])
  for i = 2, #draft do
    table.insert(lines, "  " .. draft[i])
  end
  table.insert(lines, rule(80))
  vim.list_extend(lines, o.footer or {
    "",
    "  -- INSERT -- ⏵⏵ auto mode on · 1 background task · ctrl+t to hide",
    "",
    "  ◯ progress line",
  })
  return table.concat(lines, "\n") .. "\n\n"
end

local NORMAL_FOOTER = { "", "  ⏵⏵ auto mode on · 1 background task · ctrl+t to hide", "", "  ◯ progress line" }

describe("screen.is_rule", function()
  it("accepts a plain rule of ≥ 20 U+2500 and a rule with a short label", function()
    assert.is_true(screen.is_rule(rule(20)))
    assert.is_true(screen.is_rule("  " .. rule(80) .. "  "))
    assert.is_true(screen.is_rule(rule(30) .. " api " .. rule(3)))
    assert.is_true(screen.is_rule(rule(18) .. " my label " .. rule(2)))
  end)

  it("rejects short rules, long labels, text before the rule and a label at the end", function()
    assert.is_false(screen.is_rule(rule(19)))
    assert.is_false(screen.is_rule(rule(30) .. " " .. string.rep("x", 31) .. " " .. rule(3)))
    assert.is_false(screen.is_rule("foo " .. rule(40)))
    assert.is_false(screen.is_rule(rule(40) .. " tail"))
    assert.is_false(screen.is_rule(""))
    assert.is_false(screen.is_rule("╭" .. rule(40) .. "╮"))
  end)
end)

describe("screen.parse", function()
  it("fullscreen INSERT: mode insert, draft without ❯ and NBSP", function()
    local p = screen.parse(frame({ draft = { "fix the bug in" } }))
    assert.are.equal("insert", p.mode)
    assert.are.equal("fix the bug in", p.draft)
  end)

  it("fullscreen INSERT with an empty draft and a multi-line draft", function()
    assert.are.same({ mode = "insert", draft = "" }, screen.parse(frame()))
    local p = screen.parse(frame({ draft = { "line one", "line two  " } }))
    assert.are.equal("insert", p.mode)
    assert.are.equal("line one\n  line two", p.draft)
  end)

  it("fullscreen NORMAL (no label; not yet checked on a real fullscreen Claude Code): mode normal", function()
    local p = screen.parse(frame({ draft = { "draft" }, footer = NORMAL_FOOTER }))
    assert.are.equal("normal", p.mode)
    assert.are.equal("draft", p.draft)
  end)

  it("VISUAL and VISUAL LINE: mode visual with the label; another label: other", function()
    local v = screen.parse(frame({ footer = { "", "  -- VISUAL -- ⏵⏵ auto mode on", "" } }))
    assert.are.equal("visual", v.mode)
    assert.are.equal("VISUAL", v.label)
    local vl = screen.parse(frame({ footer = { "", "  -- VISUAL LINE -- ⏵⏵ auto mode on" } }))
    assert.are.equal("visual", vl.mode)
    assert.are.equal("VISUAL LINE", vl.label)
    local o = screen.parse(frame({ footer = { "", "  -- REPLACE --" } }))
    assert.are.equal("other", o.mode)
    assert.are.equal("REPLACE", o.label)
  end)

  it("a permission dialog (no ❯ line under the top rule): dialog", function()
    local text = table.concat({
      " Claude Code v2.1.337",
      "",
      rule(80),
      " Bash command",
      "   rm -rf build",
      " Do you want to proceed?",
      " ❯ 1. Yes",
      "   2. No",
      rule(80),
      "",
      "  -- INSERT --",
    }, "\n")
    local p = screen.parse(text)
    assert.are.equal("dialog", p.mode)
    assert.is_nil(p.draft)
  end)

  it("a menu whose selected item follows the top rule (❯ + ASCII space + number): dialog", function()
    local text = table.concat(
      { "", rule(60), " ❯ 1. Default (recommended)", "   2. Opus", rule(60), "", "  Enter to confirm" },
      "\n"
    )
    assert.are.equal("dialog", screen.parse(text).mode)
    -- A draft that starts with "1." after ❯ + NBSP is a prompt, not a menu.
    assert.are.equal("insert", screen.parse(frame({ draft = { "1. first point" } })).mode)
  end)

  it('a transcript line "❯ text" (ASCII space) between two rules, a dialog below: dialog, never normal', function()
    local text = table.concat({
      "> earlier",
      rule(40),
      "❯ fix the bug in app.lua",
      rule(40),
      " Edit file src/app.lua",
      " Do you want to make this edit?",
      "   Yes",
      "   No, and tell Claude what to do differently",
    }, "\n")
    local p = screen.parse(text)
    assert.are.equal("dialog", p.mode)
    assert.is_nil(p.draft)
    -- The same with "❯" + U+00A0 is the prompt box.
    assert.are.equal("insert", screen.parse(frame({ draft = { "fix the bug in app.lua" } })).mode)
  end)

  it("a bare ❯ with no NBSP under the top rule: dialog", function()
    local text = table.concat({ rule(40), "❯", rule(40), "", "  -- INSERT --" }, "\n")
    assert.are.equal("dialog", screen.parse(text).mode)
  end)

  it("no prompt box at all: unknown", function()
    assert.are.equal("unknown", screen.parse("just some shell output\n$ ").mode)
    assert.are.equal("unknown", screen.parse("").mode)
    assert.are.equal("unknown", screen.parse(nil).mode)
  end)

  it("a footer taller than 12 lines: unknown", function()
    local footer = { "", "  -- INSERT --" }
    for i = 1, 11 do
      table.insert(footer, "  agent " .. i)
    end
    local p = screen.parse(frame({ footer = footer }))
    assert.are.equal("unknown", p.mode)
    assert.matches("footer too tall", p.reason)
    -- Exactly 12 lines is fine.
    table.remove(footer)
    assert.are.equal("insert", screen.parse(frame({ footer = footer })).mode)
  end)

  it("a conversation line with ≥ 20 ─ above the box does not confuse it", function()
    local p = screen.parse(
      frame({ above = { rule(40), "| a | b |", rule(25) .. " Summary " .. rule(5), "" }, draft = { "x" } })
    )
    assert.are.equal("insert", p.mode)
    assert.are.equal("x", p.draft)
  end)

  it("a conversation rule plus a dialog without rules is never insert or normal", function()
    local text =
      table.concat({ "> answer", rule(40), "some text", "", " Do you want to proceed?", " ❯ 1. Yes", "" }, "\n")
    local p = screen.parse(text)
    assert.is_true(p.mode == "unknown" or p.mode == "dialog", p.mode)
  end)

  it('only the footer is searched: "-- INSERT --" in the conversation does not count', function()
    local p = screen.parse(frame({ above = { "  -- INSERT -- was shown here earlier" }, footer = NORMAL_FOOTER }))
    assert.are.equal("normal", p.mode)
  end)

  it("the label is searched in the first 2 non-empty footer lines only", function()
    local p =
      screen.parse(frame({ footer = { "", "  ⏵⏵ auto mode on", "", "  2 background tasks", "  -- INSERT --" } }))
    assert.are.equal("normal", p.mode)
  end)

  it("CRLF line ends parse the same", function()
    local p = screen.parse((frame({ draft = { "crlf" } }):gsub("\n", "\r\n")))
    assert.are.equal("insert", p.mode)
    assert.are.equal("crlf", p.draft)
  end)
end)

describe("screen draft compare", function()
  it("NBSP after ❯ and inside the draft, ASCII space after ❯, trailing spaces: same draft", function()
    local a = screen.normalize_draft({ P .. NBSP .. "hello" .. NBSP .. "world  " })
    local b = screen.normalize_draft({ P .. " hello world" })
    assert.are.equal("hello world", a)
    assert.is_true(screen.same_draft(a, b))
  end)

  it("a changed draft (dG + A cleared it) is not the same", function()
    local before = screen.normalize_draft({ P .. NBSP .. "keep this" })
    local after = screen.normalize_draft({ P .. NBSP })
    assert.are.equal("", after)
    assert.is_false(screen.same_draft(before, after))
    assert.is_false(screen.same_draft(nil, after))
  end)

  it("empty lines at the end of the box are dropped", function()
    assert.are.equal("a", screen.normalize_draft({ P .. NBSP .. "a", "  ", "" }))
  end)
end)

describe("screen.drop_partial_first_line", function()
  it("drops up to the first newline", function()
    assert.are.equal("b\nc", screen.drop_partial_first_line("tial a\nb\nc"))
    assert.are.equal("nonl", screen.drop_partial_first_line("nonl"))
  end)
end)
