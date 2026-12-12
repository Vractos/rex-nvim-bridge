-- lua/rex-bridge/agents.lua: Claude classification, root record + owner rule, event
-- order, scan. Rex calls go to a fake runner.
--
-- Fixtures: view_rev31.json, process_rev31_stub.json and program_status_rev31.json
-- were recorded on a scratch Rex 1.0.1 server (rev 31) with a stub "claude".

local h = dofile("tests/helpers.lua")
local agents = require("rex-bridge.agents")
local rex = require("rex-bridge.rex")
local watch = require("rex-bridge.watch")

local OWN = "block:01a25264-6aa0-7c25-ba6b-0bf53551e402"
local API = "block:01a25264-6cf9-757e-ad65-56b1aadf1d66" -- label "api", this tab
local TESTS = "block:01a25264-7597-731c-a62e-9fdb85c9df89" -- label "tests", tab 2
local BIN = "/fake/bin/rex"

-- Claude Code 2.1.337 as Rex reports it (checked against Rex API revision 31 on a real
-- Claude pane, read-only): the process name is the version string.
local CLAUDE_2_1_337 = {
  pid = 89235,
  user_id = 501,
  name = "2.1.337",
  argv0 = "claude",
  path = "/Users/u/.local/share/claude/versions/2.1.337",
  invoked_path = "/Users/u/.local/bin/claude",
  cwd = "/Users/u/shop",
}
local ZSH = { pid = 10, user_id = 501, name = "zsh", argv0 = "-zsh", path = "/bin/zsh", cwd = "/Users/u/shop" }

---@param name string
---@return table
local function json_fixture(name)
  return vim.json.decode(h.fixture(name), { luanil = { object = true, array = true } })
end

---@param value table
---@return table
local function ok_json(value)
  return { code = 0, stdout = vim.json.encode(value), stderr = "" }
end

describe("agents.is_claude_proc", function()
  it("recognises Claude 2.1.337 by argv0, invoked_path or path, never by name", function()
    assert.is_true(agents.is_claude_proc(CLAUDE_2_1_337))
    assert.is_true(
      agents.is_claude_proc({ pid = 1, name = "2.1.337", argv0 = "node", path = "/x/claude/versions/2.1.337" })
    )
    assert.is_true(
      agents.is_claude_proc({ pid = 1, name = "x", argv0 = "x", invoked_path = "/Users/u/.local/bin/claude" })
    )
    assert.is_true(agents.is_claude_proc(json_fixture("process_rev31_stub.json").foreground))
    assert.is_false(agents.is_claude_proc({ pid = 1, name = "claude", argv0 = "-zsh", path = "/bin/zsh" }))
    assert.is_false(agents.is_claude_proc(ZSH))
    assert.is_false(agents.is_claude_proc(nil))
  end)
end)

describe("agents root record and owner rule", function()
  it("takes only the root record; claude-code children are counted", function()
    local root, children = agents.split_records(json_fixture("program_status_rev31.json").records)
    assert.are.equal("blocked", root.state)
    assert.is_nil(root.id)
    assert.are.same({ bg1 = true }, children)
  end)

  it("needs owner pid AND name; a missing owner is a mismatch", function()
    local fg = CLAUDE_2_1_337
    assert.is_true(agents.owner_matches({ owner = { pid = 89235, name = "2.1.337" } }, fg))
    local ok, why = agents.owner_matches({ state = "idle" }, fg)
    assert.is_false(ok)
    assert.matches("no owner", why)
    ok, why = agents.owner_matches({ owner = { pid = 1, name = "2.1.337" } }, fg)
    assert.is_false(ok)
    assert.matches("another process", why)
    ok, why = agents.owner_matches({ owner = { pid = 89235, name = "zsh" } }, fg)
    assert.is_false(ok)
    assert.matches("same pid but another name", why)
  end)

  it("derives the shown state", function()
    local rec = function(state, extra)
      return vim.tbl_extend(
        "force",
        { state = state, effective_app = "claude-code", owner = { pid = 89235, name = "2.1.337" } },
        extra or {}
      )
    end
    local s = agents.derive(CLAUDE_2_1_337, rec("blocked", { kind = "permission" }), { t1 = true, t2 = true })
    assert.are.equal("needs you", s.shown)
    assert.are.equal("permission", s.blocked_kind)
    assert.are.equal(2, s.tasks)
    assert.are.equal(89235, s.pid)
    assert.are.equal("2.1.337", s.proc_name)
    assert.are.equal("working", agents.derive(CLAUDE_2_1_337, rec("working")).shown)
    assert.are.equal("done", agents.derive(CLAUDE_2_1_337, rec("done")).shown)
    assert.are.equal("error", agents.derive(CLAUDE_2_1_337, rec("error")).shown)
    -- Rex docs: a state you don't know is "idle".
    assert.are.equal("idle", agents.derive(CLAUDE_2_1_337, rec("sleeping")).shown)
    -- Claude in the foreground but no record yet, or an owner mismatch: unknown.
    assert.are.equal("unknown", agents.derive(CLAUDE_2_1_337, nil).shown)
    assert.are.equal("unknown", agents.derive(CLAUDE_2_1_337, rec("idle", { owner = vim.NIL })).shown)
    local mismatch = agents.derive(CLAUDE_2_1_337, rec("idle", { owner = { pid = 89235, name = "zsh" } }))
    assert.are.equal("unknown", mismatch.shown)
    -- A record of another app is not Claude's.
    assert.are.equal("unknown", agents.derive(CLAUDE_2_1_337, { state = "idle", effective_app = "cargo" }).shown)
    -- Claude quit: the idle record outlives it.
    local exited = agents.derive(ZSH, rec("idle"))
    assert.are.equal("exited", exited.shown)
    assert.is_true(exited.agent)
    assert.is_false(exited.claude)
    local none = agents.derive(ZSH, nil)
    assert.are.equal("none", none.shown)
    assert.is_false(none.agent)
  end)
end)

describe("agents.walk_view on a recorded view", function()
  it("lists the terminal blocks other than our own, with tab and same_tab", function()
    local places, own_window = agents.walk_view(json_fixture("view_rev31.json"), OWN)
    assert.are.equal("window:01a25264-6abe-7c58-b7d3-7f49ef4e2923", own_window)
    assert.are.equal(2, #places)
    assert.are.equal(API, places[1].block_id)
    assert.are.equal("api", places[1].label)
    assert.is_true(places[1].same_tab)
    assert.are.equal(1, places[1].tab)
    assert.are.equal("tiled", places[1].layer_kind)
    assert.is_false(places[1].minimized)
    assert.are.equal(TESTS, places[2].block_id)
    assert.is_false(places[2].same_tab)
    assert.are.equal(2, places[2].tab)
  end)

  it("names a block by label, else by cwd basename", function()
    assert.are.equal("api", agents.display_name("api", "/x/shop"))
    assert.are.equal("shop", agents.display_name("shell", "/x/shop"))
    assert.are.equal("shop", agents.display_name("", "/x/shop"))
    assert.are.equal("shell", agents.display_name("shell", nil))
  end)
end)

describe("agents cache", function()
  local fake, replies, changes, autocmd
  -- view_override: session.view reply text (nil = the recorded fixture).
  -- on_view_call / on_block_call: run when such a call is issued (before it answers).
  local view_override, on_view_call, on_block_call

  ---@param list table<string, table>  block id -> { process = table, status = table }
  local function serve(list)
    replies = list
  end

  before_each(function()
    replies = {}
    changes = {}
    view_override, on_view_call, on_block_call = nil, nil, nil
    local runner
    runner, fake = h.fake_rex(function(call)
      if call.method == "session.view" then
        if on_view_call ~= nil then
          on_view_call()
        end
        return { code = 0, stdout = view_override or h.fixture("view_rev31.json") }
      end
      if call.block_method ~= nil then
        -- The reply is taken before on_block_call runs: the server answered first.
        local r = replies[call.block_id]
        local value = r and (call.block_method == "process" and r.process or r.status)
        if on_block_call ~= nil then
          on_block_call(call)
        end
        if r == nil then
          return { code = 3, stderr = "Error: block not found (status=404 code=not_found)\n" }
        end
        return ok_json(value)
      end
      return nil
    end)
    assert.is_true(rex.configure({ bin = BIN, block = OWN, runner = runner }))
    agents.configure(OWN)
    autocmd = vim.api.nvim_create_autocmd("User", {
      pattern = "RexBridgeAgentState",
      callback = function(ev)
        table.insert(changes, ev.data)
      end,
    })
  end)

  after_each(function()
    vim.api.nvim_del_autocmd(autocmd)
    agents.reset()
    rex.reset()
  end)

  ---@return RexBridgeAgent[]
  local function scan()
    local got = nil
    agents.scan(function(list, err)
      assert.is_nil(err)
      got = list
    end)
    assert.is_true(h.wait_for(function()
      return got ~= nil
    end))
    return got
  end

  local function calls_of(block_method)
    local n = 0
    for _, c in ipairs(fake.calls) do
      if c.block_method == block_method then
        n = n + 1
      end
    end
    return n
  end

  it("scans session.view + process and program_status per terminal block, and fires the state change", function()
    serve({
      [API] = { process = json_fixture("process_rev31_stub.json"), status = json_fixture("program_status_rev31.json") },
      [TESTS] = { process = { foreground = ZSH }, status = { records = {} } },
    })
    local list = scan()
    assert.are.equal(1, #list)
    local api = list[1]
    assert.are.equal(API, api.block_id)
    assert.are.equal("api", api.name)
    assert.are.equal("needs you", api.shown)
    assert.are.equal("permission", api.blocked_kind)
    assert.are.equal(1, api.tasks)
    assert.is_true(api.same_tab)
    assert.are.same({ { block = API, old = "none", new = "needs you" } }, changes)
    assert.are.equal(2, calls_of("process"))
    assert.are.equal(2, calls_of("program_status"))
    for _, c in ipairs(fake.calls) do
      assert.is_nil(c.payload and c.payload.session_id, "no session_id in a payload")
    end
  end)

  it("keeps the other blocks when one read fails mid-scan", function()
    serve({
      [API] = { process = json_fixture("process_rev31_stub.json"), status = json_fixture("program_status_rev31.json") },
    })
    local list = scan()
    assert.are.equal(1, #list)
    assert.are.equal(API, list[1].block_id)
  end)

  it("waits for the owner's process before marking a record that came first", function()
    serve({
      [API] = { process = { foreground = ZSH }, status = { records = {} } },
      [TESTS] = { process = { foreground = ZSH }, status = { records = {} } },
    })
    scan()
    assert.are.same({}, changes)
    local stub_fg = json_fixture("process_rev31_stub.json").foreground
    -- Claude started; Rex sends its record before process_changed. The re-read of
    -- process will see Claude.
    replies[API].process = { foreground = stub_fg }
    local before = calls_of("process")
    agents.on_status(
      API,
      "",
      { state = "idle", effective_app = "claude-code", owner = { pid = stub_fg.pid, name = stub_fg.name } },
      "report"
    )
    assert.are.same({}, changes, "nothing is marked before the owner is known")
    assert.is_true(h.wait_for(function()
      return #changes == 1
    end))
    assert.are.equal(before + 1, calls_of("process"))
    assert.are.same({ block = API, old = "none", new = "idle" }, changes[1])
  end)

  it("follows a recorded Claude 2.1.337-shaped session: idle -> working -> blocked -> left the foreground", function()
    serve({
      [API] = { process = { foreground = ZSH }, status = { records = {} } },
      [TESTS] = { process = { foreground = ZSH }, status = { records = {} } },
    })
    scan()
    local owner = { pid = CLAUDE_2_1_337.pid, name = CLAUDE_2_1_337.name }
    local events = {
      { kind = "process_changed", block_id = API, payload = { foreground = CLAUDE_2_1_337 } },
      {
        kind = "program_status_changed",
        block_id = API,
        payload = { id = "", record = { state = "idle", effective_app = "claude-code", owner = owner } },
      },
      {
        kind = "program_status_changed",
        block_id = API,
        payload = { id = "", record = { state = "working", effective_app = "claude-code", owner = owner } },
      },
      {
        kind = "program_status_changed",
        block_id = API,
        payload = { id = "t1", record = { id = "t1", state = "working", effective_app = "claude-code", owner = owner } },
      },
      {
        kind = "program_status_changed",
        block_id = API,
        payload = {
          id = "",
          record = { state = "blocked", kind = "question", effective_app = "claude-code", owner = owner },
        },
      },
      { kind = "program_status_removed", block_id = API, payload = { ids = { "", "t1" }, reason = "foreground" } },
      { kind = "process_changed", block_id = API, payload = { foreground = ZSH } },
    }
    local handlers = {
      on_status = agents.on_status,
      on_status_removed = agents.on_status_removed,
      on_process = agents.on_process,
      on_gone = agents.on_gone,
      invalidate_view = agents.invalidate_view,
    }
    for _, ev in ipairs(events) do
      watch.dispatch(ev, handlers, OWN)
      if ev.payload.id == "t1" then
        assert.are.equal(1, agents.get(API).tasks)
      end
    end
    local shown = {}
    for _, c in ipairs(changes) do
      table.insert(shown, c.new)
    end
    assert.are.same({ "unknown", "idle", "working", "needs you", "unknown", "none" }, shown)
  end)

  it("a record without owner shows unknown (no re-read loop)", function()
    serve({
      [API] = { process = { foreground = CLAUDE_2_1_337 }, status = { records = {} } },
      [TESTS] = { process = { foreground = ZSH }, status = { records = {} } },
    })
    scan()
    local before = calls_of("process")
    agents.on_status(API, "", { state = "idle", effective_app = "claude-code" }, "report")
    vim.wait(50)
    assert.are.equal("unknown", agents.get(API).shown)
    assert.are.equal(before, calls_of("process"))
  end)

  it("block_closed only schedules a rescan; it removes nothing by itself", function()
    serve({
      [API] = { process = { foreground = CLAUDE_2_1_337 }, status = { records = {} } },
      [TESTS] = { process = { foreground = ZSH }, status = { records = {} } },
    })
    scan()
    local views_before = 0
    for _, c in ipairs(fake.calls) do
      if c.method == "session.view" then
        views_before = views_before + 1
      end
    end
    agents.on_gone(API, "block_closed")
    assert.is_not_nil(agents.get(API), "still cached until a scan says otherwise")
    assert.is_true(h.wait_for(function()
      local views = 0
      for _, c in ipairs(fake.calls) do
        if c.method == "session.view" then
          views = views + 1
        end
      end
      return views > views_before
    end, 1000))
  end)

  ---@param n_before integer
  ---@return boolean
  local function views_more_than(n_before)
    local n = 0
    for _, c in ipairs(fake.calls) do
      if c.method == "session.view" then
        n = n + 1
      end
    end
    return n > n_before
  end

  local function views()
    local n = 0
    for _, c in ipairs(fake.calls) do
      if c.method == "session.view" then
        n = n + 1
      end
    end
    return n
  end

  it("a layout event re-reads session.view only: known blocks keep their state and get the new place", function()
    serve({
      [API] = { process = json_fixture("process_rev31_stub.json"), status = json_fixture("program_status_rev31.json") },
      [TESTS] = { process = { foreground = ZSH }, status = { records = {} } },
    })
    scan()
    assert.is_false(agents.get(API).focused)
    local view = json_fixture("view_rev31.json")
    view.windows[1].focused_block_id = API -- the user clicked the api pane
    view_override = vim.json.encode(view)
    local before_views, before_proc, before_status = views(), calls_of("process"), calls_of("program_status")
    agents.invalidate_view()
    assert.is_true(h.wait_for(function()
      local a = agents.get(API)
      return a ~= nil and a.focused
    end))
    assert.are.equal(before_views + 1, views())
    assert.are.equal(before_proc, calls_of("process"), "no process read for known blocks")
    assert.are.equal(before_status, calls_of("program_status"), "no program_status read for known blocks")
    assert.are.equal("needs you", agents.get(API).shown)
  end)

  it("a light scan reads a block whose last read failed; resync re-reads every block", function()
    serve({
      [API] = { process = json_fixture("process_rev31_stub.json"), status = json_fixture("program_status_rev31.json") },
    })
    scan() -- TESTS fails (not_found)
    assert.is_true(agents._entry(TESTS).read_failed)
    replies[TESTS] = { process = { foreground = CLAUDE_2_1_337 }, status = { records = {} } }
    local before_proc = calls_of("process")
    agents.invalidate_view()
    assert.is_true(h.wait_for(function()
      return agents._entry(TESTS) ~= nil and not agents._entry(TESTS).read_failed
    end))
    assert.are.equal(before_proc + 1, calls_of("process"), "only the failed block is read again")
    assert.are.equal("unknown", agents.get(TESTS).shown)
    agents.resync()
    assert.is_true(h.wait_for(function()
      return calls_of("process") == before_proc + 3
    end))
  end)

  it("an event that arrives while the scan's reads are in flight wins over the older read", function()
    local owner = { pid = CLAUDE_2_1_337.pid, name = CLAUDE_2_1_337.name }
    local working = { records = { { state = "working", effective_app = "claude-code", owner = owner } } }
    serve({
      [API] = { process = { foreground = CLAUDE_2_1_337 }, status = working },
      [TESTS] = { process = { foreground = ZSH }, status = { records = {} } },
    })
    scan()
    assert.are.equal("working", agents.get(API).shown)
    -- Second scan: right after the server answered API's program_status read
    -- ("working"), Claude goes blocked and that event reaches Neovim before the
    -- scan's replies are applied.
    on_block_call = function(call)
      if call.block_id == API and call.block_method == "program_status" then
        on_block_call = nil
        agents.on_status(
          API,
          "",
          { state = "blocked", kind = "permission", effective_app = "claude-code", owner = owner },
          "report"
        )
      end
    end
    scan()
    assert.is_nil(on_block_call, "the event was injected")
    assert.are.equal("needs you", agents.get(API).shown)
    local shown = {}
    for _, c in ipairs(changes) do
      table.insert(shown, c.old .. ">" .. c.new)
    end
    assert.are.same({ "none>working", "working>needs you" }, shown, "no spurious needs you -> working")
  end)

  it("scan(cb) asked during a light scan gets a full scan's result", function()
    serve({
      [API] = { process = { foreground = ZSH }, status = { records = {} } },
      [TESTS] = { process = { foreground = ZSH }, status = { records = {} } },
    })
    scan()
    local before_proc = calls_of("process")
    replies[API].process = { foreground = CLAUDE_2_1_337 } -- no event told us
    local got = nil
    on_view_call = function()
      on_view_call = nil
      -- the light scan of a layout event is running now
      agents.scan(function(list)
        got = list
      end)
    end
    agents.invalidate_view()
    assert.is_true(h.wait_for(function()
      return got ~= nil
    end))
    assert.are.equal(before_proc + 2, calls_of("process"), "light scan read nothing, the full one read both")
    assert.are.equal(1, #got)
    assert.are.equal(API, got[1].block_id)
    assert.is_true(views_more_than(2))
  end)

  it("reports not_configured when Rex is off", function()
    agents.reset()
    local got_err = nil
    agents.scan(function(_, err)
      got_err = err
    end)
    assert.is_true(h.wait_for(function()
      return got_err ~= nil
    end))
    assert.are.equal("not_configured", got_err.code)
  end)
end)
