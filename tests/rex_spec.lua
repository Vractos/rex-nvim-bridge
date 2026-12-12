local h = dofile("tests/helpers.lua")
local log = require("rex-bridge.log")
local rex = require("rex-bridge.rex")

local BLOCK = "block:01a20a62-5a24-7320-a7ce-a65f4c07aca6"
local BIN = "/fake/bin/rex"

---Configure rex.lua with a fake runner.
---@param responses table[]
---@return FakeRun[] runs
local function use_fake(responses)
  local runner, runs = h.fake_runner(responses)
  assert.is_true(rex.configure({ bin = BIN, block = BLOCK, runner = runner }))
  return runs
end

---Run an async rex function and wait for its callback.
---@param start fun(cb: fun(v: unknown, e: RexBridgeRexError|nil))
---@return { value: unknown, err: RexBridgeRexError|nil, fast: boolean }
local function await(start)
  local got = nil
  start(function(v, e)
    got = { value = v, err = e, fast = vim.in_fast_event() }
  end)
  assert.is_true(
    h.wait_for(function()
      return got ~= nil
    end),
    "callback never ran"
  )
  return got
end

describe("rex.classify (from stderr, not from the exit status)", function()
  it("takes the server code from code=", function()
    local e = rex.classify({
      code = 3,
      stderr = 'Error: stream response "control-3" failed: netapi: no handler for method "x" (status=404 code=method_not_found)\n',
    })
    assert.are.equal("method_not_found", e.code)
    assert.matches("^Error: stream response", e.msg)
  end)

  it("uses code= whatever the exit status is", function()
    assert.are.equal("not_found", rex.classify({ code = 1, stderr = "Error: x (status=404 code=not_found)" }).code)
    assert.are.equal("conflict", rex.classify({ code = 7, stderr = "Error: x (status=409 code=conflict)" }).code)
  end)

  it("maps a CLI target-not-found message without code= to target_gone", function()
    local e = rex.classify({
      code = 3,
      stderr = 'Error: session target "block:0000" not found: no open block has ID "block:0000"\n',
    })
    assert.are.equal("target_gone", e.code)
  end)

  it("maps the -b form `block target ... not found` to target_gone", function()
    local e = rex.classify({ code = 3, stderr = 'Error: block target "block:1234" not found in session\n' })
    assert.are.equal("target_gone", e.code)
  end)

  it("maps target-not-found to target_gone even with another exit status", function()
    local e = rex.classify({ code = 1, stderr = 'Error: session target "block:0000" not found: gone' })
    assert.are.equal("target_gone", e.code)
  end)

  it("prefers code= over the target-not-found text", function()
    local e = rex.classify({ code = 3, stderr = 'Error: target "x" not found (status=404 code=session_not_found)' })
    assert.are.equal("session_not_found", e.code)
  end)

  it("does not infer not_found from exit 3 alone", function()
    local e = rex.classify({ code = 3, stderr = "" })
    assert.are.equal("exit_3", e.code)
    assert.matches("rex exited with code 3", e.msg)
  end)

  it("names a CLI usage error exit_2 and keeps only the first line as msg", function()
    local e = rex.classify({
      code = 2,
      stderr = 'Error: invalid session_id: session ID must start with "session:": "x"\n\nUsage:\n  rex api call METHOD [ARGS] [flags]\n',
    })
    assert.are.equal("exit_2", e.code)
    assert.are.equal('Error: invalid session_id: session ID must start with "session:": "x"', e.msg)
    assert.matches("Usage:", e.stderr)
  end)

  it("never infers timeout from the exit status (rex exits 130 on SIGTERM)", function()
    local e = rex.classify({ code = 130, signal = 0, stderr = "Error: interrupted\n" })
    assert.are.equal("exit_130", e.code)
    assert.are.equal("Error: interrupted", e.msg)
    assert.are.equal("exit_124", rex.classify({ code = 124, signal = 0, stderr = "" }).code)
  end)

  it("names a signal kill", function()
    assert.are.equal("signal_9", rex.classify({ code = 0, signal = 9, stderr = "" }).code)
  end)

  it("treats a signal kill with code 0 as a failure", function()
    assert.is_true(rex.failed({ code = 0, signal = 15 }))
    assert.is_false(rex.failed({ code = 0, signal = 0 }))
    assert.is_true(rex.failed({ code = 3 }))
  end)
end)

describe("rex.call", function()
  after_each(function()
    rex.reset()
  end)

  it("runs `rex api call -s $REX_BLOCK METHOD -` with JSON on stdin", function()
    local runs = use_fake({ { code = 0, stdout = '{"session_id":"session:1"}', stderr = "" } })
    local got = await(function(cb)
      rex.call("session.view", { foo = "bar baz" }, cb)
    end)
    assert.is_nil(got.err)
    assert.are.same({ session_id = "session:1" }, got.value)
    assert.are.same({
      BIN,
      "--autostart=false",
      "--timeout",
      "3s",
      "api",
      "call",
      "-s",
      BLOCK,
      "session.view",
      "-",
    }, runs[1].cmd)
    assert.are.equal('{"foo":"bar baz"}', runs[1].opts.stdin)
    -- The process timeout is rex.lua's own timer, not vim.system's `timeout` option.
    assert.is_nil(runs[1].opts.timeout)
    assert.is_true(runs[1].opts.text)
  end)

  it("calls back on the main loop, never synchronously", function()
    use_fake({ { code = 0, stdout = "{}", stderr = "" } })
    local ran_sync = false
    local inside = true
    local got = await(function(cb)
      rex.call("session.view", nil, function(v, e)
        ran_sync = inside
        cb(v, e)
      end)
      inside = false
    end)
    assert.is_false(ran_sync)
    assert.is_false(got.fast)
  end)

  it("encodes nil and {} args as {} (not [])", function()
    local runs = use_fake({})
    await(function(cb)
      rex.call("session.view", nil, cb)
    end)
    await(function(cb)
      rex.call("session.view", {}, cb)
    end)
    assert.are.equal("{}", runs[1].opts.stdin)
    assert.are.equal("{}", runs[2].opts.stdin)
  end)

  it("never sends a payload with session_id, and does not spawn", function()
    local runs = use_fake({})
    local got = await(function(cb)
      rex.call("session.view", { session_id = "session:abc" }, cb)
    end)
    assert.is_nil(got.value)
    assert.are.equal("bad_payload", got.err.code)
    assert.matches("session_id", got.err.msg)
    assert.are.equal(0, #runs)
  end)

  it("rejects list args", function()
    local runs = use_fake({})
    local got = await(function(cb)
      rex.call("session.view", { 1, 2 }, cb)
    end)
    assert.are.equal("bad_payload", got.err.code)
    assert.are.equal(0, #runs)
  end)

  it("reports a non-zero exit with the stderr classification", function()
    use_fake({ { code = 3, stdout = "", stderr = 'Error: session target "block:x" not found: no open block\n' } })
    local got = await(function(cb)
      rex.call("session.view", nil, cb)
    end)
    assert.is_nil(got.value)
    assert.are.equal("target_gone", got.err.code)
  end)

  it("reports a JSON decode failure as bad_json", function()
    use_fake({ { code = 0, stdout = "not json {", stderr = "" } })
    local got = await(function(cb)
      rex.call("session.view", nil, cb)
    end)
    assert.is_nil(got.value)
    assert.are.equal("bad_json", got.err.code)
  end)

  it("reports empty stdout as bad_json", function()
    use_fake({ { code = 0, stdout = "", stderr = "" } })
    local got = await(function(cb)
      rex.call("session.view", nil, cb)
    end)
    assert.are.equal("bad_json", got.err.code)
  end)

  it("decodes null members as nil", function()
    use_fake({ { code = 0, stdout = '{"foreground":null,"list":[]}', stderr = "" } })
    local got = await(function(cb)
      rex.call("x.y", nil, cb)
    end)
    assert.is_nil(got.err)
    assert.is_nil(got.value.foreground)
    assert.are.same({}, got.value.list)
  end)

  it("reports a spawn failure as spawn_failed", function()
    use_fake({ { raise = "ENOENT: no such file or directory" } })
    local got = await(function(cb)
      rex.call("session.view", nil, cb)
    end)
    assert.are.equal("spawn_failed", got.err.code)
    assert.matches("ENOENT", got.err.msg)
  end)

  it("reports not_configured when Rex is off", function()
    rex.reset()
    local got = await(function(cb)
      rex.call("session.view", nil, cb)
    end)
    assert.are.equal("not_configured", got.err.code)
  end)
end)

describe("rex process timeout (rex.lua's own backstop)", function()
  local saved = {}

  before_each(function()
    saved = {
      call = rex.CALL_PROCESS_TIMEOUT_MS,
      action = rex.ACTION_PROCESS_TIMEOUT_MS,
      grace = rex.KILL_GRACE_MS,
    }
    rex.CALL_PROCESS_TIMEOUT_MS = 40
    rex.ACTION_PROCESS_TIMEOUT_MS = 60
    rex.KILL_GRACE_MS = 30
  end)

  after_each(function()
    rex.CALL_PROCESS_TIMEOUT_MS = saved.call
    rex.ACTION_PROCESS_TIMEOUT_MS = saved.action
    rex.KILL_GRACE_MS = saved.grace
    rex.reset()
  end)

  it("reports timeout when rex exits 130 'Error: interrupted' on our SIGTERM", function()
    local runner, proc = h.hanging_runner({ on_term = { code = 130, signal = 0, stderr = "Error: interrupted\n" } })
    assert.is_true(rex.configure({ bin = BIN, block = BLOCK, runner = runner }))
    local got = await(function(cb)
      rex.call("session.view", nil, cb)
    end)
    assert.is_nil(got.value)
    assert.are.equal("timeout", got.err.code)
    assert.matches("within 40 ms", got.err.msg)
    assert.are.same({ 15 }, proc.signals)
  end)

  it("sends SIGKILL after the grace when rex ignores SIGTERM, and still reports timeout", function()
    local runner, proc = h.hanging_runner({ on_kill = { code = 0, signal = 9, stderr = "" } })
    assert.is_true(rex.configure({ bin = BIN, block = BLOCK, runner = runner }))
    local got = await(function(cb)
      rex.call("session.view", nil, cb)
    end)
    assert.are.equal("timeout", got.err.code)
    assert.are.same({ 15, 9 }, proc.signals)
  end)

  it("answers once, even when the process never exits after SIGKILL", function()
    local runner, proc = h.hanging_runner({})
    assert.is_true(rex.configure({ bin = BIN, block = BLOCK, runner = runner }))
    local answers = 0
    local got = await(function(cb)
      rex.call("session.view", nil, function(v, e)
        answers = answers + 1
        cb(v, e)
      end)
    end)
    assert.are.equal("timeout", got.err.code)
    assert.are.same({ 15, 9 }, proc.signals)
    -- A late exit after the timeout answer is logged, not delivered twice.
    proc.exit({ code = 0, signal = 9, stderr = "" })
    vim.wait(50)
    assert.are.equal(1, answers)
  end)

  it("uses the action timeout for do_action", function()
    local runner = h.hanging_runner({ on_term = { code = 130, signal = 0, stderr = "Error: interrupted\n" } })
    assert.is_true(rex.configure({ bin = BIN, block = BLOCK, runner = runner }))
    local got = await(function(cb)
      rex.do_action("bridge_status", nil, cb)
    end)
    assert.are.equal("timeout", got.err.code)
    assert.matches("within 60 ms", got.err.msg)
  end)

  it("does not kill a process that answers in time", function()
    local runner, proc = h.hanging_runner({})
    assert.is_true(rex.configure({ bin = BIN, block = BLOCK, runner = runner }))
    rex.CALL_PROCESS_TIMEOUT_MS = 200
    local got = nil
    rex.call("session.view", nil, function(v, e)
      got = { value = v, err = e }
    end)
    proc.exit({ code = 0, signal = 0, stdout = '{"ok":true}', stderr = "" })
    assert.is_true(h.wait_for(function()
      return got ~= nil
    end))
    vim.wait(300)
    assert.is_nil(got.err)
    assert.are.same({ ok = true }, got.value)
    assert.are.same({}, proc.signals)
  end)
end)

describe("rex.block", function()
  after_each(function()
    rex.reset()
  end)

  it("wraps the short method in block.method with {} args by default", function()
    local runs = use_fake({})
    await(function(cb)
      rex.block("block:target", "process", nil, cb)
    end)
    assert.are.equal("block.method", runs[1].cmd[9])
    local payload = runs[1].opts.stdin
    assert.is_not_nil(payload:find('"args":{}', 1, true))
    assert.is_nil(payload:find("session_id", 1, true))
    local decoded = vim.json.decode(payload)
    assert.are.equal("block:target", decoded.block_id)
    assert.are.equal("process", decoded.method)
    assert.are.same({ "args", "block_id", "method" }, vim.fn.sort(vim.tbl_keys(decoded)))
  end)

  it("keeps given args", function()
    local runs = use_fake({})
    await(function(cb)
      rex.block("block:target", "format", { format = "text", max_bytes = 65536 }, cb)
    end)
    local d = vim.json.decode(runs[1].opts.stdin)
    assert.are.same({ format = "text", max_bytes = 65536 }, d.args)
  end)
end)

describe("rex.all", function()
  after_each(function()
    rex.reset()
  end)

  it("calls back with {} for an empty list", function()
    local got = await(function(cb)
      rex.all({}, function(results, first_err)
        cb(results, first_err)
      end)
    end)
    assert.are.same({}, got.value)
    assert.is_nil(got.err)
  end)

  it("keeps results in call order and reports the first error", function()
    use_fake({
      { code = 0, stdout = '{"n":1}', stderr = "" },
      { code = 1, stdout = "", stderr = "Error: bad (status=400 code=bad_request)" },
      { code = 0, stdout = '{"n":3}', stderr = "" },
    })
    local got = await(function(cb)
      rex.all({
        function(c)
          rex.call("a.one", nil, c)
        end,
        function(c)
          rex.call("a.two", nil, c)
        end,
        function(c)
          rex.call("a.three", nil, c)
        end,
      }, cb)
    end)
    assert.are.same({ n = 1 }, got.value[1])
    assert.is_nil(got.value[2])
    assert.are.same({ n = 3 }, got.value[3])
    assert.are.equal("bad_request", got.err.code)
  end)

  it("ignores a second answer from the same call and logs it", function()
    os.remove(log.file())
    local finished = 0
    rex.all({
      function(c)
        c(1, nil)
        c(2, nil)
      end,
      function(c)
        vim.schedule(function()
          c(3, nil)
        end)
      end,
    }, function(results)
      finished = finished + 1
      assert.are.same({ 1, 3 }, results)
    end)
    assert.is_true(h.wait_for(function()
      return finished == 1
    end))
    vim.wait(50)
    assert.are.equal(1, finished)
    local content = h.read(log.file()) or ""
    assert.is_not_nil(content:find("ERROR rex.all: call answered twice", 1, true))
  end)
end)

describe("rex.do_action", function()
  after_each(function()
    rex.reset()
  end)

  it("passes -s and -b with our block and the args as JSON on stdin", function()
    local runs = use_fake({ { code = 0, stdout = '{"action":"existing"}', stderr = "" } })
    local got = await(function(cb)
      rex.do_action("bridge_panel", { name = "lazygit", op = "show" }, cb)
    end)
    assert.is_nil(got.err)
    assert.are.same({ action = "existing" }, got.value)
    assert.are.same({
      BIN,
      "--autostart=false",
      "--timeout",
      "30s",
      "do",
      "--json",
      "-s",
      BLOCK,
      "-b",
      BLOCK,
      "bridge_panel",
      "--args",
      "-",
    }, runs[1].cmd)
    assert.are.same({ name = "lazygit", op = "show" }, vim.json.decode(runs[1].opts.stdin))
    assert.is_nil(runs[1].opts.timeout)
  end)

  it("sends {} when there are no args", function()
    local runs = use_fake({ { code = 0, stdout = "null", stderr = "" } })
    local got = await(function(cb)
      rex.do_action("bridge_status", nil, cb)
    end)
    assert.is_nil(got.err)
    assert.is_nil(got.value)
    assert.are.equal("{}", runs[1].opts.stdin)
  end)

  it("reports an unknown action (no code=) by exit status fallback", function()
    use_fake({ { code = 1, stdout = "", stderr = 'Error: no action named "nope". Run "rex actions" to list them.\n' } })
    local got = await(function(cb)
      rex.do_action("nope", nil, cb)
    end)
    assert.are.equal("exit_1", got.err.code)
    assert.matches("no action named", got.err.msg)
  end)

  it("rejects a bad process_timeout_ms without spawning", function()
    local runs = use_fake({})
    local got = await(function(cb)
      rex.do_action("bridge_status", nil, cb, { process_timeout_ms = 0 })
    end)
    assert.are.equal("bad_payload", got.err.code)
    assert.are.equal(0, #runs)
  end)

  it("rejects a bad action name without spawning", function()
    local runs = use_fake({})
    local got = await(function(cb)
      rex.do_action("x; rm -rf", nil, cb)
    end)
    assert.are.equal("bad_payload", got.err.code)
    assert.are.equal(0, #runs)
  end)
end)

describe("rex.stream", function()
  after_each(function()
    rex.reset()
  end)

  it("splits lines across chunks", function()
    local lines, rest = rex.split_lines("", "a\nb")
    assert.are.same({ "a" }, lines)
    assert.are.equal("b", rest)
    lines, rest = rex.split_lines(rest, "c\r\nd\n")
    assert.are.same({ "bc", "d" }, lines)
    assert.are.equal("", rest)
  end)

  it("runs `rex events -s $REX_BLOCK --json` and delivers lines on the main loop", function()
    local spawned = nil
    assert.is_true(rex.configure({
      bin = BIN,
      block = BLOCK,
      runner = function(cmd, opts, on_exit)
        spawned = { cmd = cmd, opts = opts, on_exit = on_exit }
        return { kill = function() end }
      end,
    }))
    local lines, exit_err, exited = {}, nil, false
    local stream, err = rex.stream(function(line)
      assert.is_false(vim.in_fast_event())
      table.insert(lines, line)
    end, function(e)
      exit_err, exited = e, true
    end)
    assert.is_nil(err)
    assert.is_not_nil(stream)
    assert.are.same({ BIN, "--autostart=false", "events", "-s", BLOCK, "--json" }, spawned.cmd)

    local timer = assert(vim.uv.new_timer())
    timer:start(0, 0, function()
      timer:close()
      spawned.opts.stdout(nil, '{"type":"a"}\n{"ty')
      spawned.opts.stdout(nil, 'pe":"b"}\n')
      spawned.on_exit({ code = 0, signal = 0 })
    end)
    assert.is_true(h.wait_for(function()
      return exited
    end))
    assert.are.same({ '{"type":"a"}', '{"type":"b"}' }, lines)
    assert.is_nil(exit_err)
  end)

  it("classifies a failed stream exit from its stderr", function()
    local spawned = nil
    assert.is_true(rex.configure({
      bin = BIN,
      block = BLOCK,
      runner = function(_cmd, opts, on_exit)
        spawned = { opts = opts, on_exit = on_exit }
        return { kill = function() end }
      end,
    }))
    local exit_err = nil
    rex.stream(function() end, function(e)
      exit_err = e
    end)
    spawned.opts.stderr(nil, 'Error: session target "block:x" not found: gone\n')
    spawned.on_exit({ code = 3, signal = 0 })
    assert.is_true(h.wait_for(function()
      return exit_err ~= nil
    end))
    assert.are.equal("target_gone", exit_err.code)
  end)

  ---Configure a stream runner whose process is driven by the test.
  ---@return table proc   from h.hanging_runner
  ---@return { err: RexBridgeRexError|nil, exited: boolean, lines: string[] } seen
  ---@return RexBridgeStream stream
  local function start_stream(behavior)
    local runner, proc = h.hanging_runner(behavior)
    assert.is_true(rex.configure({ bin = BIN, block = BLOCK, runner = runner }))
    local seen = { err = nil, exited = false, lines = {} }
    local stream = assert(rex.stream(function(line)
      table.insert(seen.lines, line)
    end, function(e)
      seen.err, seen.exited = e, true
    end))
    return proc, seen, stream
  end

  it("stop() sends SIGTERM and reports the real 130 'Error: interrupted' exit as nil", function()
    local proc, seen, stream = start_stream({
      on_term = { code = 130, signal = 0, stderr_chunk = "Error: interrupted\n" },
    })
    stream.stop()
    assert.is_true(h.wait_for(function()
      return seen.exited
    end))
    assert.is_nil(seen.err)
    assert.are.same({ 15 }, proc.signals)
  end)

  it("stop() reports a kill by the signal itself as nil", function()
    local _, seen, stream = start_stream({ on_term = { code = 0, signal = 15 } })
    stream.stop()
    assert.is_true(h.wait_for(function()
      return seen.exited
    end))
    assert.is_nil(seen.err)
  end)

  it("stop() escalates to SIGKILL when rex ignores SIGTERM", function()
    local saved = rex.KILL_GRACE_MS
    rex.KILL_GRACE_MS = 30
    local proc, seen, stream = start_stream({ on_kill = { code = 0, signal = 9 } })
    stream.stop()
    assert.is_true(h.wait_for(function()
      return seen.exited
    end))
    rex.KILL_GRACE_MS = saved
    assert.is_nil(seen.err)
    assert.are.same({ 15, 9 }, proc.signals)
  end)

  it("still reports a 130 exit without stop() as an error", function()
    local proc, seen = start_stream({})
    proc.stderr("Error: interrupted\n")
    proc.exit({ code = 130, signal = 0 })
    assert.is_true(h.wait_for(function()
      return seen.exited
    end))
    assert.are.equal("exit_130", seen.err.code)
    assert.are.same({}, proc.signals)
  end)

  it("logs an unterminated last line and a stderr read error", function()
    os.remove(log.file())
    local saved_level = log.get_level()
    assert.is_true(log.set_level("debug"))
    local proc, seen = start_stream({})
    proc.stdout('{"type":"a"}\n{"type":"cut')
    proc.stderr_error("EIO")
    proc.exit({ code = 0, signal = 0 })
    assert.is_true(h.wait_for(function()
      return seen.exited
    end))
    assert.is_true(log.set_level(saved_level))
    assert.are.same({ '{"type":"a"}' }, seen.lines)
    local content = h.read(log.file()) or ""
    assert.is_not_nil(content:find("dropped unterminated last line", 1, true))
    assert.is_not_nil(content:find("ERROR rex events: stderr read error", 1, true))
  end)
end)

describe("rex.configure", function()
  it("rejects a block value that is not a block id", function()
    local ok, err = rex.configure({ bin = BIN, block = "session:abc" })
    assert.is_false(ok)
    assert.matches("block must be a block id", err)
    assert.is_false(rex.is_configured())
  end)
end)
