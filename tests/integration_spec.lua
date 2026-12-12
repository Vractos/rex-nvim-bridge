-- Optional integration test against the real `rex`, read-only: session.view,
-- server.version and one lookup of a block id that does not exist. Skips when not
-- inside a Rex pane.

local h = dofile("tests/helpers.lua")
local rex = require("rex-bridge.rex")

local block = vim.env.REX_BLOCK
local bin = vim.fn.exepath("rex")
local in_rex = block ~= nil and block ~= "" and bin ~= ""

---@param start fun(cb: fun(v: unknown, e: RexBridgeRexError|nil))
---@return { value: unknown, err: RexBridgeRexError|nil }
local function await(start)
  local got = nil
  start(function(v, e)
    got = { value = v, err = e }
  end)
  assert.is_true(
    h.wait_for(function()
      return got ~= nil
    end, 8000),
    "rex did not answer"
  )
  return got
end

describe("integration with the real rex (read-only)", function()
  if not in_rex then
    pending("REX_BLOCK is unset or rex is not on PATH: skipped")
    return
  end

  after_each(function()
    rex.reset()
  end)

  it("resolves our session through -s $REX_BLOCK", function()
    assert.is_true(rex.configure({ bin = bin, block = block }))
    local got = await(function(cb)
      rex.call("session.view", nil, cb)
    end)
    assert.is_nil(got.err)
    assert.matches("^session:", got.value.session_id)
  end)

  it("reads server.version", function()
    assert.is_true(rex.configure({ bin = bin, block = block }))
    local got = await(function(cb)
      rex.call("server.version", nil, cb)
    end)
    assert.is_nil(got.err)
    assert.are.equal("number", type(got.value.api_revision))
  end)

  it("reports a block that does not exist as target_gone", function()
    assert.is_true(rex.configure({ bin = bin, block = "block:00000000-0000-0000-0000-000000000000" }))
    local got = await(function(cb)
      rex.call("session.view", nil, cb)
    end)
    assert.is_nil(got.value)
    assert.are.equal("target_gone", got.err.code)
  end)
end)
