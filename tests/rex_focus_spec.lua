-- rex/rex_bridge/focus.lua (bridge_focus) against a stub `rex`. NOT a test of Rex
-- behaviour (Neovim runs LuaJIT, the stub is ours); scripts/test-rex.sh runs the
-- action on a scratch server.

local h = dofile("tests/helpers.lua")

describe("bridge_focus against a stub rex", function()
  local saved_rex, saved_path, stub, logged, focus, view

  before_each(function()
    saved_rex = _G.rex
    saved_path = package.path
    package.path = vim.fn.getcwd() .. "/rex/?.lua;" .. package.path
    package.loaded["rex_bridge.focus"] = nil
    logged = {}
    view = {
      windows = {
        {
          window_id = "window:1",
          layers = {
            { layer_id = "layer:t", kind = "tiled", blocks = { { block_id = "block:nvim" } } },
            {
              layer_id = "layer:f",
              kind = "floating",
              state = "minimized",
              blocks = { { block_id = "block:claude" } },
            },
          },
        },
        {
          window_id = "window:2",
          layers = { { layer_id = "layer:t2", kind = "tiled", blocks = { { block_id = "block:tests" } } } },
        },
      },
    }
    stub = { calls = {}, fail = {} }
    stub.session = {
      view = function(args)
        table.insert(stub.calls, { "view", args })
        if stub.fail.view then
          return nil, stub.fail.view
        end
        return vim.deepcopy(view)
      end,
      focus_block = function(args)
        table.insert(stub.calls, { "focus_block", args })
        if stub.fail.focus_block then
          return nil, stub.fail.focus_block
        end
        return { revision = 9 }
      end,
    }
    _G.rex = stub
    focus = require("rex_bridge.focus").new({
      log = function(level, msg)
        table.insert(logged, level .. " " .. msg)
        return "/state/rex.log", nil
      end,
    })
  end)

  after_each(function()
    _G.rex = saved_rex
    package.path = saved_path
    package.loaded["rex_bridge.focus"] = nil
  end)

  it("declares block as its one arg", function()
    assert.are.same({ block = "string" }, focus.args)
  end)

  it("focuses a block of this session (also a hidden panel) with no session_id", function()
    local r = focus.run({ origin = "api" }, { block = "block:claude" })
    assert.are.same({ action = "focused", block_id = "block:claude", window_id = "window:1", restored = true }, r)
    assert.are.same({ "focus_block", { block_id = "block:claude" } }, stub.calls[2])
    assert.is_nil(stub.calls[2][2].session_id)
  end)

  it("focuses a block in another tab", function()
    local r = focus.run({}, { block = "block:tests" })
    assert.are.equal("window:2", r.window_id)
    assert.is_false(r.restored)
  end)

  it("answers gone for a block that is not in this session, without calling focus_block", function()
    local r = focus.run({}, { block = "block:elsewhere" })
    assert.are.equal("gone", r.action)
    assert.are.equal(1, #stub.calls)
  end)

  it("checks its required arg itself (Rex does not on rev 31)", function()
    local ok, err = pcall(focus.run, {}, {})
    assert.is_false(ok)
    assert.matches("^bridge_focus: block is required", err)
    ok = pcall(focus.run, {}, { block = "session:1" })
    assert.is_false(ok)
    assert.matches("block is required", logged[#logged])
  end)

  it("fails with the reason when a session call fails, and logs it", function()
    stub.fail.view = "server busy"
    local ok, err = pcall(focus.run, {}, { block = "block:claude" })
    assert.is_false(ok)
    assert.matches("session.view failed: server busy", err)
    stub.fail.view = nil
    stub.fail.focus_block = "block is detached"
    ok, err = pcall(focus.run, {}, { block = "block:claude" })
    assert.is_false(ok)
    assert.matches("focus_block failed: block is detached", err)
    assert.matches("^error bridge_focus: focus_block failed", logged[#logged])
  end)

  it("has no zoom code", function()
    local text = h.read("rex/rex_bridge/focus.lua")
    assert.is_nil(text:find("zoom_block", 1, true))
    assert.is_nil(text:find("tiled_zoomed", 1, true))
    assert.is_nil(text:find("rex.bind", 1, true))
  end)
end)
