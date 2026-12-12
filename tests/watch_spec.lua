-- lua/rex-bridge/watch.lua on event lines recorded from Rex API revision 31.
--
-- The fixtures in tests/fixtures/events_rev31_*.jsonl were recorded with
-- `rex events -s <block> --json` on a scratch Rex 1.0.1 server (API rev 31) with a
-- stub "claude" (Perl, OSC 7501 reports). Paths, user and host names are replaced;
-- nothing else is changed.

local h = dofile("tests/helpers.lua")
local rex = require("rex-bridge.rex")
local watch = require("rex-bridge.watch")

local OWN_AGENTS = "block:01a25264-6aa0-7c25-ba6b-0bf53551e402"
local CLAUDE_1 = "block:01a25264-6cf9-757e-ad65-56b1aadf1d66"
local OWN_MOVE = "block:01a25265-5102-7b33-8415-39cf3afc40db"
local OWN_MOVE_WINDOW = "window:01a25265-5111-7242-8f7e-7a35344d2ed2"
local BIN = "/fake/bin/rex"

---Handlers that record every call.
---@return RexBridgeWatchHandlers handlers
---@return table[] got
local function recorder()
  local got = {}
  local handlers = {}
  for _, name in ipairs({ "on_status", "on_status_removed", "on_process", "on_gone", "invalidate_view", "resync" }) do
    handlers[name] = function(...)
      table.insert(got, { name, ... })
    end
  end
  return handlers, got
end

describe("watch.parse on recorded rev 31 lines", function()
  it("drops every noise line before any JSON decode", function()
    local lines = h.fixture_lines("events_rev31_agents.jsonl")
    local decodes = 0
    local original = vim.json.decode
    vim.json.decode = function(...)
      decodes = decodes + 1
      return original(...)
    end
    local noise, events = 0, 0
    local ok, err = pcall(function()
      for _, line in ipairs(lines) do
        if watch.is_noise(line) then
          noise = noise + 1
        end
        local ev, perr = watch.parse(line)
        assert.is_nil(perr)
        if ev ~= nil then
          events = events + 1
        end
      end
    end)
    vim.json.decode = original
    assert.is_true(ok, tostring(err))
    -- 11 client_connected + 10 client_disconnected + 4 block_owner_changed
    assert.are.equal(25, noise)
    assert.are.equal(#lines - noise, decodes, "noise lines must not be decoded")
    assert.are.equal(#lines - noise, events)
  end)

  it('takes the block event kind from event.payload.name and the root id as ""', function()
    local kinds = {}
    local root_seen, child_seen = false, false
    for _, line in ipairs(h.fixture_lines("events_rev31_agents.jsonl")) do
      local ev = watch.parse(line)
      if ev ~= nil then
        kinds[ev.kind] = (kinds[ev.kind] or 0) + 1
        if ev.kind == "program_status_changed" then
          assert.are.equal(CLAUDE_1:sub(1, 6), ev.block_id:sub(1, 6))
          if ev.payload.id == "" then
            root_seen = true
          else
            child_seen = true
            assert.are.equal("bg1", ev.payload.id)
          end
        end
      end
    end
    assert.are.equal(6, kinds.program_status_changed)
    assert.are.equal(5, kinds.process_changed)
    assert.are.equal(1, kinds.program_status_removed)
    assert.are.equal(1, kinds.child_exited)
    assert.are.equal(1, kinds.block_closed)
    assert.are.equal(7, kinds.session_view_changed)
    assert.is_true(root_seen)
    assert.is_true(child_seen)
  end)

  it("parses the top-level session_destroyed", function()
    local found = nil
    for _, line in ipairs(h.fixture_lines("events_rev31_tab_move.jsonl")) do
      local ev = watch.parse(line)
      if ev ~= nil and ev.kind == "session_destroyed" then
        found = ev
      end
    end
    assert.is_not_nil(found)
    assert.matches("^session:", found.session_id)
  end)

  it("reports an undecodable line without raising", function()
    local ev, err = watch.parse('{"type":"session_event","payload":')
    assert.is_nil(ev)
    assert.is_string(err)
    assert.is_nil(watch.parse(""))
  end)

  it("does not drop a line that only mentions a noise word in a message", function()
    local line =
      '{"type":"session_event","payload":{"session_id":"session:1","event":{"type":"block_event","payload":{"block_id":"block:2","creator_name":"com.superlogical.terminal","name":"program_status_changed","payload":{"id":"","record":{"state":"idle","msg":"\\"client_connected\\" seen"},"reason":"report"}}}}}'
    assert.is_false(watch.is_noise(line))
    assert.are.equal("program_status_changed", watch.parse(line).kind)
  end)
end)

describe("watch.is_stale", function()
  it("is true for session_destroyed and for block_closed / window_closed of our own block or window", function()
    local stale = {}
    for _, line in ipairs(h.fixture_lines("events_rev31_tab_move.jsonl")) do
      local ev = watch.parse(line)
      if ev ~= nil and watch.is_stale(ev, OWN_MOVE, OWN_MOVE_WINDOW) then
        table.insert(stale, ev.kind .. ":" .. tostring(ev.block_id or ev.window_id or ev.session_id):sub(1, 8))
      end
    end
    assert.are.same({ "window_closed:window:0", "block_closed:block:01", "session_destroyed:session:" }, stale)
  end)

  it("is false for block_closed of another block", function()
    for _, line in ipairs(h.fixture_lines("events_rev31_agents.jsonl")) do
      local ev = watch.parse(line)
      if ev ~= nil then
        assert.is_false(watch.is_stale(ev, OWN_AGENTS, nil), ev.kind)
      end
    end
  end)
end)

describe("watch.dispatch", function()
  it("maps the recorded events to the agents handlers", function()
    local handlers, got = recorder()
    for _, line in ipairs(h.fixture_lines("events_rev31_agents.jsonl")) do
      local ev = watch.parse(line)
      if ev ~= nil then
        watch.dispatch(ev, handlers, OWN_AGENTS)
      end
    end
    local names = {}
    for _, g in ipairs(got) do
      names[g[1]] = (names[g[1]] or 0) + 1
    end
    assert.are.equal(6, names.on_status)
    assert.are.equal(1, names.on_status_removed)
    -- 5 process_changed, one of them for our own block (not dispatched)
    assert.are.equal(4, names.on_process)
    assert.are.equal(2, names.on_gone) -- child_exited + block_closed
    -- 2 block_created + 7 session_view_changed + 1 window_created
    assert.are.equal(10, names.invalidate_view)
    for _, g in ipairs(got) do
      if g[1] == "on_status" then
        assert.are.equal("string", type(g[3]))
        assert.are.equal("table", type(g[4]))
        assert.are.equal("report", g[5])
      elseif g[1] == "on_status_removed" then
        assert.are.same({ "", "bg1" }, g[3])
        assert.are.equal("child_exited", g[4])
      end
    end
  end)

  it('passes reason "foreground" when Claude leaves the foreground', function()
    local handlers, got = recorder()
    local own = "block:01a2526e-97a8-7a44-a224-9db8ff74d510"
    for _, line in ipairs(h.fixture_lines("events_rev31_foreground.jsonl")) do
      local ev = watch.parse(line)
      if ev ~= nil then
        watch.dispatch(ev, handlers, own)
      end
    end
    local removed = nil
    local order = {}
    for _, g in ipairs(got) do
      if g[1] == "on_status_removed" then
        removed = g
      end
      if g[1] == "on_status_removed" or g[1] == "on_process" then
        table.insert(order, g[1])
      end
    end
    assert.are.same({ "" }, removed[3])
    assert.are.equal("foreground", removed[4])
    -- The removal comes before the process_changed back to the shell.
    assert.are.same({ "on_process", "on_process", "on_process", "on_status_removed", "on_process" }, order)
  end)

  it("passes a null foreground as nil", function()
    local handlers, got = recorder()
    watch.dispatch(
      { kind = "process_changed", block_id = "block:x", payload = { foreground = vim.NIL } },
      handlers,
      "block:own"
    )
    assert.are.same({ { "on_process", "block:x", nil } }, got)
  end)
end)

describe("watch.backoff_ms", function()
  it("is 1, 2, 4 ... 30 s", function()
    local got = {}
    for i = 1, 8 do
      table.insert(got, watch.backoff_ms(i))
    end
    assert.are.same({ 1000, 2000, 4000, 8000, 16000, 30000, 30000, 30000 }, got)
  end)
end)

describe("watch stream lifetime", function()
  local fake, view_reply, saved_backoff, saved_poll
  -- #fake.streams at each session.view call: proves the order "check, then spawn".
  local streams_at_view

  before_each(function()
    saved_backoff, saved_poll = watch.BACKOFF_MS, watch.POLL_MS
    watch.BACKOFF_MS = { 30, 60 }
    watch.POLL_MS = 20
    view_reply = { code = 0, stdout = '{"session_id":"session:new","revision":1,"windows":[]}' }
    streams_at_view = {}
    local runner
    runner, fake = h.fake_rex(function(call)
      if call.method == "session.view" then
        table.insert(streams_at_view, #fake.streams)
        return view_reply
      end
      return nil
    end)
    assert.is_true(rex.configure({ bin = BIN, block = OWN_MOVE, runner = runner }))
  end)

  after_each(function()
    watch.stop()
    rex.reset()
    watch.BACKOFF_MS, watch.POLL_MS = saved_backoff, saved_poll
  end)

  it("runs `rex events -s $REX_BLOCK --json` and dispatches lines", function()
    local handlers, got = recorder()
    assert.is_true(watch.start({ own_block = OWN_MOVE, handlers = handlers }))
    assert.are.equal(1, #fake.streams)
    assert.are.equal("up", (watch.status()))
    for _, line in ipairs(h.fixture_lines("events_rev31_agents.jsonl")) do
      if not watch.is_noise(line) then
        fake.streams[1].line(line)
        break
      end
    end
    assert.is_true(h.wait_for(function()
      return #got > 0
    end))
  end)

  ---@param got table[]
  ---@param name string
  ---@return integer
  local function count(got, name)
    local n = 0
    for _, g in ipairs(got) do
      if g[1] == name then
        n = n + 1
      end
    end
    return n
  end

  ---Start, feed `lines` to the first stream, and check the immediate restart:
  ---session.view first, then a new stream, never "down", no poll, one full resync.
  ---@param lines string[]
  ---@param own_window string|nil
  ---@return table[] got
  local function expect_immediate_restart(lines, own_window)
    watch.BACKOFF_MS = { 5000 } -- only an immediate restart passes the wait below
    local handlers, got = recorder()
    local states, polls = {}, 0
    handlers.on_state = function(st)
      table.insert(states, st)
    end
    handlers.poll = function(cb)
      polls = polls + 1
      cb(true)
    end
    assert.is_true(watch.start({ own_block = OWN_MOVE, handlers = handlers }))
    watch.set_own_window(own_window)
    for _, line in ipairs(lines) do
      fake.streams[1].line(line)
    end
    assert.is_true(h.wait_for(function()
      return #fake.streams >= 2
    end, 1000))
    assert.are.same({ 15 }, fake.streams[1].signals, "the stale stream is killed")
    assert.are.same({ 1 }, streams_at_view, "session.view ran once, before the new stream")
    assert.are.equal("up", (watch.status()))
    assert.is_false(vim.tbl_contains(states, "down"), "never down")
    assert.are.equal(0, polls, "no fallback poll")
    assert.are.equal(1, count(got, "resync"), "a full resync, not a light invalidate")
    return got
  end

  it("restarts at once after our own block_closed (tab moved) and checks session.view first", function()
    local got = expect_immediate_restart(h.fixture_lines("events_rev31_tab_move.jsonl"), nil)
    -- The stale stream's later lines (block_closed of the other block) went nowhere.
    assert.are.equal(0, count(got, "on_gone"))
  end)

  it("restarts at once after session_destroyed when session.view still finds our block", function()
    expect_immediate_restart({ '{"type":"session_destroyed","payload":{"session_id":"session:old"}}' }, nil)
  end)

  it("restarts at once after window_closed of our own window", function()
    local lines = {}
    for _, line in ipairs(h.fixture_lines("events_rev31_tab_move.jsonl")) do
      if line:find('"window_closed"', 1, true) then
        table.insert(lines, line)
      end
    end
    assert.are.equal(1, #lines)
    expect_immediate_restart(lines, OWN_MOVE_WINDOW)
  end)

  it("runs one fallback poll at a time, even when ticks and FocusGained come while it is in flight", function()
    watch.BACKOFF_MS = { 5000 }
    local handlers = recorder()
    local pending = {}
    handlers.poll = function(cb)
      table.insert(pending, cb)
    end
    assert.is_true(watch.start({ own_block = OWN_MOVE, handlers = handlers }))
    fake.streams[1].exit({ code = 1, stderr = "Error: server went away\n" })
    assert.is_true(h.wait_for(function()
      return #pending == 1
    end))
    vim.api.nvim_exec_autocmds("FocusGained", {})
    vim.api.nvim_exec_autocmds("FocusGained", {})
    vim.wait(100) -- several 20 ms ticks
    assert.are.equal(1, #pending, "no second poll while the first has not answered")
    pending[1](true)
    assert.is_true(h.wait_for(function()
      return #pending == 2
    end))
    local _, poll_ok = watch.status()
    assert.is_true(poll_ok)
  end)

  it("stops for good when session.view says our block is gone (target_gone)", function()
    view_reply = { code = 3, stderr = 'Error: session target "block:x" not found: no open block has ID block:x\n' }
    local states = {}
    local handlers = recorder()
    handlers.on_state = function(s)
      table.insert(states, s)
    end
    assert.is_true(watch.start({ own_block = OWN_MOVE, handlers = handlers }))
    fake.streams[1].line('{"type":"session_destroyed","payload":{"session_id":"session:old"}}')
    assert.is_true(h.wait_for(function()
      return (watch.status()) == "stopped"
    end))
    assert.are.equal(1, #fake.streams)
    assert.are.same({ "up", "stopped" }, states)
  end)

  it("restarts with backoff after the stream exits, and polls only while Neovim has focus", function()
    watch.BACKOFF_MS = { 400, 800 }
    local polls = 0
    local handlers = recorder()
    handlers.poll = function(cb)
      polls = polls + 1
      cb(false)
    end
    assert.is_true(watch.start({ own_block = OWN_MOVE, handlers = handlers }))
    vim.api.nvim_exec_autocmds("FocusLost", {})
    fake.streams[1].exit({ code = 1, stderr = "Error: server went away\n" })
    assert.is_true(h.wait_for(function()
      return (watch.status()) == "down"
    end))
    vim.wait(60)
    assert.are.equal(0, polls, "no poll without focus")
    vim.api.nvim_exec_autocmds("FocusGained", {})
    assert.is_true(h.wait_for(function()
      return polls > 0
    end))
    local _, poll_ok = watch.status()
    assert.is_false(poll_ok)
    assert.is_true(h.wait_for(function()
      return #fake.streams == 2
    end, 3000))
    assert.are.equal("up", (watch.status()))
    local before = polls
    vim.wait(80)
    assert.are.equal(before, polls, "the poll stops once the stream is back")
  end)

  it("stop() kills the stream and a later exit is quiet", function()
    local states = {}
    local handlers = recorder()
    handlers.on_state = function(s)
      table.insert(states, s)
    end
    assert.is_true(watch.start({ own_block = OWN_MOVE, handlers = handlers }))
    watch.stop()
    assert.are.same({ 15 }, fake.streams[1].signals)
    vim.wait(80)
    assert.are.equal("off", (watch.status()))
    assert.are.equal(1, #fake.streams)
    assert.are.same({ "up" }, states)
  end)

  it("refuses to start when Rex is off", function()
    rex.reset()
    local ok, err = watch.start({ own_block = OWN_MOVE, handlers = {} })
    assert.is_false(ok)
    assert.matches("Rex features are off", err)
  end)
end)
