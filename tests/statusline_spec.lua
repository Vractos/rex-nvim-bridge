-- lua/rex-bridge/statusline.lua: badge text, zero Rex calls per redraw, refresh
-- throttle.

local h = dofile("tests/helpers.lua")
local agents = require("rex-bridge.agents")
local rex = require("rex-bridge.rex")
local statusline = require("rex-bridge.statusline")
local target = require("rex-bridge.target")

local function agent(name, shown, extra)
  return vim.tbl_extend("force", {
    block_id = "block:" .. name,
    name = name,
    shown = shown,
    claude = shown ~= "exited",
    agent = true,
  }, extra or {})
end

describe("statusline.badge", function()
  it("shows the target's state", function()
    local list = { agent("api", "idle"), agent("tests", "working") }
    assert.are.same(
      { text = "claude: tests working", hl = "DiagnosticInfo" },
      statusline.badge(list, "block:tests", "up", nil)
    )
    assert.are.same({ text = "claude: api idle", hl = "DiagnosticOk" }, statusline.badge(list, "block:api", "up", nil))
  end)

  it("shows the only Claude when there is no target", function()
    assert.are.same(
      { text = "claude: api needs you", hl = "DiagnosticError" },
      statusline.badge({ agent("api", "needs you"), agent("old", "exited") }, nil, "up", nil)
    )
  end)

  it("shows the only Claude in this tab when several run and there is no target", function()
    local list = { agent("api", "idle", { same_tab = true }), agent("tests", "working", { same_tab = false }) }
    assert.are.equal("claude: api idle", statusline.badge(list, nil, "up", nil).text)
  end)

  it("counts several Claudes without a target, and says none when there is none", function()
    assert.are.equal(
      "claude: 2 agents",
      statusline.badge({ agent("a", "idle"), agent("b", "done") }, nil, "up", nil).text
    )
    assert.are.same({ text = "claude: none", hl = "Comment" }, statusline.badge({}, nil, "up", nil))
    assert.are.equal("claude: none", statusline.badge({ agent("old", "exited") }, nil, "up", nil).text)
  end)

  it("shows ? while the stream is down and the poll failed, or stopped", function()
    local list = { agent("api", "idle") }
    assert.are.equal("claude: api ?", statusline.badge(list, "block:api", "down", false).text)
    assert.are.equal("claude: api ?", statusline.badge(list, "block:api", "down", nil).text)
    assert.are.equal("claude: api idle", statusline.badge(list, "block:api", "down", true).text)
    assert.are.equal("claude: api ?", statusline.badge(list, "block:api", "stopped", nil).text)
    assert.are.equal("claude: ?", statusline.badge({}, nil, "down", false).text)
  end)
end)

describe("statusline component", function()
  local saved_lualine

  before_each(function()
    saved_lualine = package.loaded["lualine"]
    statusline._reset()
  end)

  after_each(function()
    package.loaded["lualine"] = saved_lualine
    target.reset()
    agents.reset()
    rex.reset()
  end)

  it("is hidden outside Rex", function()
    rex.reset()
    local c = statusline.component()
    assert.is_false(c.cond())
    assert.are.equal("", c[1]())
  end)

  it("makes zero Rex calls per redraw", function()
    local runner, fake = h.fake_rex(function()
      return nil
    end)
    assert.is_true(rex.configure({ bin = "/fake/rex", block = "block:01a2-own", runner = runner }))
    agents.configure("block:01a2-own")
    target.configure("block:01a2-own")
    local c = statusline.component()
    for _ = 1, 200 do
      assert.is_true(c.cond())
      assert.are.equal("claude: none", c[1]())
      assert.are.equal("Comment", c.color())
    end
    vim.wait(30)
    assert.are.equal(0, #fake.calls)
    assert.are.equal(0, #fake.streams)
  end)

  it("refreshes lualine at most once per 100 ms, and once more at the end of the window", function()
    local refreshes = 0
    package.loaded["lualine"] = {
      refresh = function()
        refreshes = refreshes + 1
      end,
    }
    for _ = 1, 50 do
      statusline.request_refresh()
    end
    assert.are.equal(1, refreshes)
    assert.is_true(h.wait_for(function()
      return refreshes == 2
    end, 500))
    vim.wait(150)
    assert.are.equal(2, refreshes)
  end)

  it("logs a failing lualine.refresh instead of raising", function()
    package.loaded["lualine"] = {
      refresh = function()
        error("boom")
      end,
    }
    statusline.request_refresh()
    local text = h.read(require("rex-bridge.log").file()) or ""
    assert.matches("lualine.refresh failed", text)
  end)
end)
