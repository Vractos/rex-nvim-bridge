-- lua/rex-bridge/target.lua: block-keyed persistence, validation, auto-resolve, and
-- "block_closed alone never clears a target".

local h = dofile("tests/helpers.lua")
local agents = require("rex-bridge.agents")
local rex = require("rex-bridge.rex")
local state = require("rex-bridge.state")
local target = require("rex-bridge.target")
local watch = require("rex-bridge.watch")

local OWN = "block:01a25264-6aa0-7c25-ba6b-0bf53551e402"
local API = "block:01a25264-6cf9-757e-ad65-56b1aadf1d66"
local TESTS = "block:01a25264-7597-731c-a62e-9fdb85c9df89"
local BIN = "/fake/bin/rex"

local function claude(pid, cwd)
  return { pid = pid, name = "2.1.337", argv0 = "claude", path = "/u/.local/share/claude/versions/2.1.337", cwd = cwd }
end
local ZSH = { pid = 10, name = "zsh", argv0 = "-zsh", path = "/bin/zsh" }

describe("target", function()
  local fake, replies, notes, restore_notify

  ---@return string
  local function target_file()
    local uuid = assert(state.block_uuid(OWN))
    return assert(state.path("target-" .. uuid .. ".json"))
  end

  before_each(function()
    replies = {}
    local runner
    runner, fake = h.fake_rex(function(call)
      if call.method == "session.view" then
        return { code = 0, stdout = h.fixture("view_rev31.json") }
      end
      if call.block_method ~= nil then
        local r = replies[call.block_id]
        if r == nil then
          return { code = 3, stderr = "Error: block not found (status=404 code=not_found)\n" }
        end
        if r.fail ~= nil then
          return r.fail
        end
        local value = call.block_method == "process" and { foreground = r.fg } or { records = r.records or {} }
        return { code = 0, stdout = vim.json.encode(value) }
      end
      return nil
    end)
    assert.is_true(rex.configure({ bin = BIN, block = OWN, runner = runner }))
    agents.configure(OWN)
    target.configure(OWN)
    os.remove(target_file())
    notes, restore_notify = h.capture_notify()
  end)

  after_each(function()
    restore_notify()
    os.remove(target_file())
    target.reset()
    agents.reset()
    rex.reset()
  end)

  ---@param block string
  ---@return RexBridgeAgent
  local function scanned_agent(block)
    local done = false
    agents.scan(function()
      done = true
    end)
    assert.is_true(h.wait_for(function()
      return done
    end))
    return assert(agents.get(block))
  end

  local function validate()
    local got = nil
    target.validate(function(t, validity, err)
      got = { t = t, validity = validity, err = err }
    end)
    assert.is_true(h.wait_for(function()
      return got ~= nil
    end))
    return got
  end

  it("is saved in STATE/target-<nvim block uuid>.json and read back by a fresh configure", function()
    replies[API] = { fg = claude(500, "/private/tmp") }
    replies[TESTS] = { fg = ZSH }
    assert.is_true(target.set(scanned_agent(API), "picked"))
    local saved = vim.json.decode(h.read(target_file()))
    assert.are.equal(API, saved.block_id)
    assert.are.equal(500, saved.pid)
    assert.are.equal("2.1.337", saved.proc_name)
    assert.are.equal("api", saved.label)
    assert.are.equal("picked", saved.how)
    assert.are.equal(1, saved.version)
    assert.is_nil(saved.session_id, "no session id: a tab can move to another session, its blocks keep their ids")
    -- realpath of the cwd (/tmp is a link on macOS; Rex reports /private/tmp).
    -- On Linux /private/tmp does not exist, so the path is kept as given.
    assert.are.equal(vim.uv.fs_realpath("/private/tmp") or "/private/tmp", saved.cwd)
    target.configure(OWN)
    local t = target.get()
    assert.are.equal(API, t.block_id)
    assert.are.equal("picked", t.how)
  end)

  it("ignores a broken or foreign saved file without raising", function()
    h.write(target_file(), "{not json")
    assert.is_nil(target.get())
    target.configure(OWN)
    h.write(
      target_file(),
      vim.json.encode({ version = 1, block_id = "session:1", pid = 1, proc_name = "x", how = "auto" })
    )
    assert.is_nil(target.get())
    assert.is_nil(target.check({ version = 2 }))
    assert.is_nil(target.check({ version = 1, block_id = "block:a", pid = 1, proc_name = "x", how = "stolen" }))
    assert.is_not_nil(target.check({ version = 1, block_id = "block:a", pid = 1, proc_name = "x", how = "auto" }))
  end)

  it("validate: a gone block clears the target and its file, with a notify", function()
    replies[API] = { fg = claude(500, "/tmp") }
    replies[TESTS] = { fg = ZSH }
    target.set(scanned_agent(API), "auto")
    replies[API] = nil -- not_found from now on
    local got = validate()
    assert.is_nil(got.t)
    assert.are.equal("gone", got.validity)
    assert.is_nil(target.get())
    assert.is_nil(vim.uv.fs_stat(target_file()))
    assert.matches("api pane is gone", notes[#notes].msg)
  end)

  it("validate: target_gone (our block or session gone) clears too", function()
    replies[API] = { fg = claude(500, "/tmp") }
    replies[TESTS] = { fg = ZSH }
    target.set(scanned_agent(API), "auto")
    replies[API] =
      { fail = { code = 3, stderr = 'Error: session target "block:x" not found: no open block has ID block:x\n' } }
    assert.are.equal("gone", validate().validity)
    assert.is_nil(target.get())
  end)

  it("validate: Claude with a new pid in the same block is kept and updated", function()
    replies[API] = { fg = claude(500, "/tmp") }
    replies[TESTS] = { fg = ZSH }
    target.set(scanned_agent(API), "picked")
    replies[API] = { fg = claude(777, "/tmp") }
    local got = validate()
    assert.are.equal("valid", got.validity)
    assert.are.equal(777, got.t.pid)
    assert.are.equal(777, vim.json.decode(h.read(target_file())).pid)
    assert.are.equal("picked", got.t.how)
  end)

  it("validate: a block without Claude clears; a failed call keeps the target", function()
    replies[API] = { fg = claude(500, "/tmp") }
    replies[TESTS] = { fg = ZSH }
    target.set(scanned_agent(API), "picked")
    replies[API] = { fail = { code = 1, stderr = "Error: something odd (status=500 code=internal)\n" } }
    local got = validate()
    assert.are.equal("error", got.validity)
    assert.is_not_nil(target.get())
    replies[API] = { fg = ZSH }
    got = validate()
    assert.are.equal("not_claude", got.validity)
    assert.is_nil(target.get())
  end)

  it("choose: one in this tab, else one in the session, else pick or none", function()
    local a = { claude = true, same_tab = true, block_id = "block:a" }
    local b = { claude = true, same_tab = false, block_id = "block:b" }
    local c = { claude = true, same_tab = false, block_id = "block:c" }
    local exited = { claude = false, same_tab = true, block_id = "block:x" }
    local agent, why = target.choose({ a, b })
    assert.are.equal("block:a", agent.block_id)
    assert.are.equal("this_tab", why)
    agent, why = target.choose({ b, exited })
    assert.are.equal("block:b", agent.block_id)
    assert.are.equal("session", why)
    assert.are.equal("pick", select(2, target.choose({ b, c })))
    assert.are.equal("none", select(2, target.choose({ exited })))
    assert.are.equal("none", select(2, target.choose({})))
  end)

  it("resolve: with no target, the only Claude in this tab becomes the target", function()
    replies[API] = { fg = claude(500, "/tmp") }
    replies[TESTS] = { fg = claude(600, "/tmp") }
    local got = nil
    target.resolve(function(t, outcome)
      got = { t = t, outcome = outcome }
    end)
    assert.is_true(h.wait_for(function()
      return got ~= nil
    end))
    assert.are.equal("ok", got.outcome)
    assert.are.equal(API, got.t.block_id)
    assert.are.equal("auto", got.t.how)
    assert.matches("Sending to api %(only Claude in this tab%)", notes[#notes].msg)
  end)

  it('resolve for a jump says which target it chose, not "Sending to"', function()
    replies[API] = { fg = claude(500, "/tmp") }
    replies[TESTS] = { fg = claude(600, "/tmp") }
    local got = nil
    target.resolve(function(t, outcome)
      got = { t = t, outcome = outcome }
    end, { purpose = "jump" })
    assert.is_true(h.wait_for(function()
      return got ~= nil
    end))
    assert.are.equal("ok", got.outcome)
    assert.are.equal("Target: api (only Claude in this tab)", (notes[#notes].msg:gsub("^rex%-bridge: ", "")))
  end)

  it("validate: an answer about the old target never changes a target picked while it was in flight", function()
    replies[API] = { fg = claude(500, "/tmp") }
    replies[TESTS] = { fg = claude(600, "/tmp") }
    target.set(scanned_agent(API), "picked")
    replies[API] = { fg = claude(501, "/tmp") } -- Claude restarted in the api pane
    local got = nil
    target.validate(function(t, validity)
      got = { t = t, validity = validity }
    end)
    -- Meanwhile the user picks "tests" (the process call above has not answered).
    assert.is_true(target.set(assert(agents.get(TESTS)), "picked"))
    assert.is_true(h.wait_for(function()
      return got ~= nil
    end))
    local t = target.get()
    assert.are.equal(TESTS, t.block_id)
    assert.are.equal(600, t.pid, "tests keeps its own pid")
    assert.are.equal(600, vim.json.decode(h.read(target_file())).pid)
    assert.are.equal("valid", got.validity, "the new target was validated")
    assert.are.equal(TESTS, got.t.block_id)
  end)

  it("validate: an old target's 'gone' answer does not clear a target picked meanwhile", function()
    replies[API] = { fg = claude(500, "/tmp") }
    replies[TESTS] = { fg = claude(600, "/tmp") }
    target.set(scanned_agent(API), "picked")
    replies[API] = nil -- the api pane closed: not_found
    local got = nil
    target.validate(function(t, validity)
      got = { t = t, validity = validity }
    end)
    assert.is_true(target.set(assert(agents.get(TESTS)), "picked"))
    assert.is_true(h.wait_for(function()
      return got ~= nil
    end))
    assert.are.equal(TESTS, target.get().block_id)
    assert.are.equal("valid", got.validity)
  end)

  it("clear_if_current clears only the target it was asked about", function()
    replies[API] = { fg = claude(500, "/tmp") }
    replies[TESTS] = { fg = claude(600, "/tmp") }
    target.set(scanned_agent(API), "picked")
    local old = assert(target.get())
    target.set(assert(agents.get(TESTS)), "picked")
    assert.is_false(target.clear_if_current(old, "bridge_focus: pane gone"))
    assert.are.equal(TESTS, target.get().block_id)
    assert.is_true(target.clear_if_current(assert(target.get()), "bridge_focus: pane gone"))
    assert.is_nil(target.get())
  end)

  it("a block_closed event alone never clears the target (tab moves look the same)", function()
    replies[API] = { fg = claude(500, "/tmp") }
    replies[TESTS] = { fg = ZSH }
    target.set(scanned_agent(API), "picked")
    local handlers = {
      on_status = agents.on_status,
      on_status_removed = agents.on_status_removed,
      on_process = agents.on_process,
      on_gone = agents.on_gone,
      invalidate_view = agents.invalidate_view,
    }
    -- The recorded tab-move stream: block_closed for every block of the moved tab.
    local closed = '{"type":"session_event","payload":{"session_id":"session:old","event":{"type":"block_closed","payload":{"block_id":"'
      .. API
      .. '"}}}}'
    watch.dispatch(assert(watch.parse(closed)), handlers, OWN)
    watch.dispatch({ kind = "child_exited", block_id = API, payload = { exit_code = 0 } }, handlers, OWN)
    vim.wait(400) -- the debounced rescan runs
    local t = target.get()
    assert.is_not_nil(t)
    assert.are.equal(API, t.block_id)
    assert.is_not_nil(vim.uv.fs_stat(target_file()))
    for _, c in ipairs(fake.calls) do
      assert.are_not.equal("do", c.kind)
    end
  end)
end)
