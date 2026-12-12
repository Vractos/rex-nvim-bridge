-- lua/rex-bridge/picker.lua and jump.lua. Rex calls go to a fake runner; the picker
-- float is driven with real keys.

local h = dofile("tests/helpers.lua")
local agents = require("rex-bridge.agents")
local jump = require("rex-bridge.jump")
local picker = require("rex-bridge.picker")
local rex = require("rex-bridge.rex")
local state = require("rex-bridge.state")
local target = require("rex-bridge.target")

local OWN = "block:01a25264-6aa0-7c25-ba6b-0bf53551e402"
local API = "block:01a25264-6cf9-757e-ad65-56b1aadf1d66"
local TESTS = "block:01a25264-7597-731c-a62e-9fdb85c9df89"

local function claude(pid)
  return {
    pid = pid,
    name = "2.1.337",
    argv0 = "claude",
    path = "/u/.local/share/claude/versions/2.1.337",
    cwd = "/tmp",
  }
end
local ZSH = { pid = 10, name = "zsh", argv0 = "-zsh", path = "/bin/zsh" }

describe("picker rows", function()
  it("formats key, target mark, name, state, cwd and place", function()
    local home = vim.env.HOME
    local rows = picker.format({
      {
        block_id = "block:a",
        name = "api",
        shown = "idle",
        claude = true,
        cwd = home .. "/shop",
        same_tab = true,
        tab = 1,
        layer_kind = "floating",
        minimized = true,
        tasks = 0,
      },
      {
        block_id = "block:b",
        name = "tests",
        shown = "working",
        claude = true,
        cwd = home .. "/shop",
        same_tab = false,
        tab = 3,
        layer_kind = "tiled",
        minimized = false,
        tasks = 2,
      },
      {
        block_id = "block:c",
        name = "hotfix",
        shown = "needs you",
        claude = true,
        cwd = "/srv/fix",
        same_tab = false,
        tab = 4,
        layer_kind = "tiled",
        minimized = false,
        tasks = 0,
        blocked_kind = "permission",
      },
      {
        block_id = "block:d",
        name = "old",
        shown = "exited",
        claude = false,
        same_tab = true,
        tab = 1,
        layer_kind = "tiled",
        minimized = false,
        tasks = 0,
      },
    }, "block:b")
    assert.are.equal("1  api     idle           ~/shop    this tab · panel (hidden)", rows[1])
    assert.are.equal("2* tests   working        ~/shop    tab 3 · 2 tasks", rows[2])
    assert.are.equal("3  hotfix  needs you      /srv/fix  tab 4 · permission", rows[3])
    assert.matches("^4  old     Claude exited", rows[4])
  end)
end)

describe("picker and jump with a fake Rex", function()
  local fake, replies, focus_reply, notes, restore_notify, view_text

  local function target_file()
    return assert(state.path("target-" .. assert(state.block_uuid(OWN)) .. ".json"))
  end

  before_each(function()
    replies = { [API] = claude(500), [TESTS] = claude(600) }
    focus_reply = nil
    view_text = h.fixture("view_rev31.json")
    local runner
    runner, fake = h.fake_rex(function(call)
      if call.method == "session.view" then
        return { code = 0, stdout = view_text }
      end
      if call.block_method ~= nil then
        local fg = replies[call.block_id]
        if fg == nil then
          return { code = 3, stderr = "Error: block not found (status=404 code=not_found)\n" }
        end
        local value = call.block_method == "process" and { foreground = fg } or { records = {} }
        return { code = 0, stdout = vim.json.encode(value) }
      end
      if call.kind == "do" then
        return focus_reply
          or { code = 0, stdout = vim.json.encode({ action = "focused", block_id = call.payload.block }) }
      end
      return nil
    end)
    assert.is_true(rex.configure({ bin = "/fake/rex", block = OWN, runner = runner }))
    agents.configure(OWN)
    target.configure(OWN)
    os.remove(target_file())
    notes, restore_notify = h.capture_notify()
  end)

  after_each(function()
    picker.close()
    restore_notify()
    os.remove(target_file())
    target.reset()
    agents.reset()
    rex.reset()
  end)

  local function do_calls()
    local found = {}
    for _, c in ipairs(fake.calls) do
      if c.kind == "do" then
        table.insert(found, c)
      end
    end
    return found
  end

  ---@param keys string
  local function press(keys)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "x", false)
  end

  it("<leader>as: scans, opens the float; 2 picks the second Claude as the target", function()
    jump.pick()
    assert.is_true(h.wait_for(picker.is_open))
    local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
    assert.are.equal(2, #lines)
    assert.matches("^1  api", lines[1])
    assert.matches("^2  tests", lines[2])
    press("2")
    assert.is_false(picker.is_open())
    local t = target.get()
    assert.are.equal(TESTS, t.block_id)
    assert.are.equal("picked", t.how)
    assert.are.equal(0, #do_calls(), "choosing does not jump")
  end)

  it("g goes to the pane under the cursor through bridge_focus; q closes", function()
    jump.pick()
    assert.is_true(h.wait_for(picker.is_open))
    press("j")
    press("g")
    assert.is_true(h.wait_for(function()
      return #do_calls() == 1
    end))
    local call = do_calls()[1]
    assert.are.equal("bridge_focus", call.action)
    assert.are.same({ block = TESTS }, call.payload)
    assert.is_true(vim.tbl_contains(call.cmd, "-s") and vim.tbl_contains(call.cmd, "-b"))
    jump.pick()
    assert.is_true(h.wait_for(picker.is_open))
    press("q")
    assert.is_false(picker.is_open())
  end)

  it("an exited Claude cannot be chosen", function()
    replies[TESTS] = ZSH
    picker.show({
      {
        block_id = TESTS,
        name = "tests",
        shown = "exited",
        claude = false,
        same_tab = false,
        tab = 2,
        layer_kind = "tiled",
        minimized = false,
        tasks = 0,
      },
    })
    press("1")
    assert.is_nil(target.get())
    assert.matches("cannot be chosen", notes[#notes].msg)
  end)

  it("show() while a picker is open replaces it; the old picker's deferred close does not close the new one", function()
    local cancels = { first = 0, second = 0 }
    local row = {
      block_id = API,
      name = "api",
      shown = "idle",
      claude = true,
      cwd = "/tmp",
      same_tab = true,
      tab = 1,
      layer_kind = "tiled",
      minimized = false,
      tasks = 0,
    }
    local first = picker.show({ row }, {
      on_cancel = function()
        cancels.first = cancels.first + 1
      end,
    })
    local second = picker.show({ row }, {
      on_cancel = function()
        cancels.second = cancels.second + 1
      end,
    })
    assert.is_false(vim.api.nvim_win_is_valid(first.win))
    -- Let the WinLeave callback that closing the first picker scheduled run.
    vim.wait(50)
    assert.is_true(picker.is_open())
    assert.is_true(vim.api.nvim_win_is_valid(second.win))
    assert.are.equal(1, cancels.first)
    assert.are.equal(0, cancels.second)
    -- Leaving the new picker still closes it (and cancels it).
    vim.cmd.wincmd("p")
    assert.is_true(h.wait_for(function()
      return not picker.is_open()
    end, 500))
    assert.are.equal(1, cancels.second)
  end)

  it("<leader>aj: a valid target is focused through bridge_focus", function()
    replies[TESTS] = ZSH
    jump.to_target()
    assert.is_true(h.wait_for(function()
      return #do_calls() == 1
    end))
    assert.are.same({ block = API }, do_calls()[1].payload)
    assert.are.equal(API, target.get().block_id) -- auto-resolved: only Claude
    assert.matches("Target: api %(only Claude in this tab%)", notes[1].msg)
    for _, n in ipairs(notes) do
      assert.is_nil(n.msg:find("Sending to", 1, true), "a jump sends nothing")
    end
  end)

  it("<leader>aj: two Claudes in this tab and no target open the picker; choosing jumps", function()
    -- Move "tests" into our own window, next to "api" (rule 1 then cannot choose).
    local view = vim.json.decode(view_text)
    local moved = table.remove(view.windows, 2).layers[1].blocks[1]
    table.insert(view.windows[1].layers[1].blocks, moved)
    view_text = vim.json.encode(view)
    jump.to_target()
    assert.is_true(h.wait_for(picker.is_open), vim.inspect(notes))
    press("<CR>")
    assert.is_true(h.wait_for(function()
      return #do_calls() == 1
    end))
    assert.are.same({ block = API }, do_calls()[1].payload)
  end)

  it("<leader>aj: bridge_focus says gone -> target cleared, one notify", function()
    replies[TESTS] = ZSH
    focus_reply = { code = 0, stdout = vim.json.encode({ action = "gone", block_id = API }) }
    jump.to_target()
    assert.is_true(h.wait_for(function()
      return #do_calls() == 1
    end))
    assert.is_true(h.wait_for(function()
      return target.get() == nil
    end))
    assert.matches("pane is gone", notes[#notes].msg)
  end)

  it("<leader>aj: an old Rex module without bridge_focus gives the reload hint", function()
    replies[TESTS] = ZSH
    focus_reply = { code = 1, stderr = 'Error: no action named "bridge_focus". Run "rex actions" to list them.\n' }
    jump.to_target()
    assert.is_true(h.wait_for(function()
      return #notes > 0 and notes[#notes].msg:find("rex config reload", 1, true) ~= nil
    end))
    assert.is_not_nil(target.get(), "a missing action is not a gone pane")
  end)

  it("<leader>aj: no Claude in the session says so", function()
    replies[API] = ZSH
    replies[TESTS] = ZSH
    jump.to_target()
    assert.is_true(h.wait_for(function()
      return #notes > 0
    end))
    assert.matches("No Claude runs in this Rex session", notes[#notes].msg)
    assert.are.equal(0, #do_calls())
  end)
end)

describe("jump.outcome", function()
  it("classifies replies and errors", function()
    assert.are.equal("focused", (jump.outcome({ action = "focused" }, nil)))
    assert.are.equal("gone", (jump.outcome({ action = "gone" }, nil)))
    assert.are.equal("error", (jump.outcome(nil, { code = "target_gone", msg = "x" })))
    assert.are.equal("error", (jump.outcome({ action = "weird" }, nil)))
    local _, msg = jump.outcome(nil, { code = "exit_1", msg = 'Error: no action named "bridge_focus".' })
    assert.matches("rex config reload", msg)
  end)
end)
