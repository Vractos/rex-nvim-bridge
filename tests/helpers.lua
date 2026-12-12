-- Shared test helpers. Loaded with dofile("tests/helpers.lua") (plenary runs specs
-- with the repo as cwd). Not a spec file.

local M = {}

---@class FakeRun
---@field cmd string[]
---@field opts table

---A vim.system-like runner that records each spawn and answers from `responses`
---(one per spawn, in order). It answers from a luv timer, i.e. in a fast event, the
---way vim.system does, so tests prove rex.lua moves callbacks to the main loop.
---@param responses table[]  { code, signal?, stdout?, stderr? } or { raise = "msg" }
---@return function runner
---@return FakeRun[] runs
function M.fake_runner(responses)
  local runs = {}
  local function runner(cmd, opts, on_exit)
    table.insert(runs, { cmd = cmd, opts = opts })
    local r = responses[#runs] or { code = 0, stdout = "{}", stderr = "" }
    if r.raise then
      error(r.raise)
    end
    local timer = assert(vim.uv.new_timer())
    timer:start(0, 0, function()
      timer:close()
      on_exit(r)
    end)
    return { kill = function() end }
  end
  return runner, runs
end

---Run fn from a luv timer, i.e. in a fast event, like libuv callbacks do.
---@param fn fun()
local function in_fast_event(fn)
  local timer = assert(vim.uv.new_timer())
  timer:start(0, 0, function()
    timer:close()
    fn()
  end)
end

---@class FakeProcBehavior
---@field on_term? table  result to exit with on SIGTERM ({code, signal, stderr?, stderr_chunk?}); nil = ignore TERM
---@field on_kill? table  result to exit with on SIGKILL; nil = never exit

---@class FakeProc
---@field signals integer[]           signals received, in order
---@field exit fun(r: table)           make the process exit with r
---@field stdout fun(chunk: string)    feed a stdout chunk to the stdout callback
---@field stderr fun(chunk: string)    feed a stderr chunk to the stderr callback
---@field stderr_error fun(err: string) feed a read error to the stderr callback

---A runner for one process that runs until the test (or a signal) ends it. Models the
---real rex CLI: SIGTERM gives exit 130 "Error: interrupted" on stderr, and a
---blocked rex may ignore SIGTERM. Everything reaches rex.lua in a fast event.
---@param behavior FakeProcBehavior
---@return function runner
---@return FakeProc proc
function M.hanging_runner(behavior)
  local opts = nil
  local on_exit = nil
  local exited = false
  ---@type FakeProc
  local proc = { signals = {} }

  function proc.exit(r)
    in_fast_event(function()
      if exited then
        return
      end
      exited = true
      if r.stderr_chunk ~= nil and opts.stderr ~= nil then
        opts.stderr(nil, r.stderr_chunk)
      end
      on_exit({ code = r.code, signal = r.signal or 0, stdout = r.stdout, stderr = r.stderr or r.stderr_chunk })
    end)
  end

  function proc.stdout(chunk)
    in_fast_event(function()
      opts.stdout(nil, chunk)
    end)
  end

  function proc.stderr(chunk)
    in_fast_event(function()
      opts.stderr(nil, chunk)
    end)
  end

  function proc.stderr_error(err)
    in_fast_event(function()
      opts.stderr(err, nil)
    end)
  end

  local function runner(_, o, cb)
    opts, on_exit = o, cb
    return {
      kill = function(_, signal)
        if exited then
          error("process already exited")
        end
        table.insert(proc.signals, signal)
        if signal == 15 and behavior.on_term ~= nil then
          proc.exit(behavior.on_term)
        elseif signal == 9 and behavior.on_kill ~= nil then
          proc.exit(behavior.on_kill)
        end
      end,
    }
  end

  return runner, proc
end

---@param pred fun(): boolean
---@param ms? integer
---@return boolean
function M.wait_for(pred, ms)
  return vim.wait(ms or 2000, pred, 5)
end

---A fresh directory under $REX_BRIDGE_STATE.
---@param name string
---@return string
function M.scratch_dir(name)
  local base = assert(vim.env.REX_BRIDGE_STATE, "REX_BRIDGE_STATE must be set")
  local dir = ("%s/%s-%d-%d"):format(base, name, vim.uv.os_getpid(), vim.uv.hrtime())
  assert(vim.fn.mkdir(dir, "p") == 1)
  return dir
end

---Read a whole file, or nil.
---@param path string
---@return string|nil
function M.read(path)
  local fh = io.open(path, "r")
  if fh == nil then
    return nil
  end
  local data = fh:read("*a")
  fh:close()
  return data
end

---Write a whole file.
---@param path string
---@param data string
function M.write(path, data)
  local fh = assert(io.open(path, "w"))
  assert(fh:write(data))
  fh:close()
end

---Replace vim.notify for the duration of a test; returns the captured list and a
---restore function.
---@return { msg: string, level: integer }[] notes
---@return fun() restore
function M.capture_notify()
  local notes = {}
  local original = vim.notify
  vim.notify = function(msg, level)
    table.insert(notes, { msg = msg, level = level })
  end
  return notes, function()
    vim.notify = original
  end
end

---@class FakeRexCall
---@field cmd string[]
---@field stdin string|nil
---@field kind "call"|"do"|"other"
---@field method? string        api method (kind "call")
---@field payload? table        decoded stdin JSON
---@field block_method? string  short name inside block.method
---@field block_id? string      block_id inside block.method
---@field action? string        rex do action (kind "do")

---@class FakeRexStream
---@field signals integer[]
---@field line fun(text: string)        feed one stdout line (a "\n" is added)
---@field exit fun(r: table)            exit with { code, signal?, stderr? }
---@field exited boolean

---@class FakeRex
---@field calls FakeRexCall[]
---@field streams FakeRexStream[]

---A runner that models every rex process the plugin starts: `rex events` streams
---run until killed (SIGTERM -> exit 130 "Error: interrupted"); other
---calls answer from responder(call) -> { code, stdout?, stderr? } (nil = exit 0 "{}").
---Everything reaches rex.lua in a fast event, like vim.system.
---@param responder fun(call: FakeRexCall): table|nil
---@return function runner
---@return FakeRex fake
function M.fake_rex(responder)
  local fake = { calls = {}, streams = {} }
  local function runner(cmd, opts, on_exit)
    if vim.tbl_contains(cmd, "events") then
      local stream = { signals = {}, exited = false }
      function stream.line(text)
        in_fast_event(function()
          opts.stdout(nil, text .. "\n")
        end)
      end
      function stream.exit(r)
        in_fast_event(function()
          if stream.exited then
            return
          end
          stream.exited = true
          if r.stderr ~= nil and opts.stderr ~= nil then
            opts.stderr(nil, r.stderr)
          end
          on_exit({ code = r.code, signal = r.signal or 0 })
        end)
      end
      table.insert(fake.streams, stream)
      return {
        kill = function(_, signal)
          if stream.exited then
            error("process already exited")
          end
          table.insert(stream.signals, signal)
          if signal == 15 or signal == 9 then
            stream.exit({ code = 130, stderr = "Error: interrupted\n" })
          end
        end,
      }
    end
    local call = { cmd = cmd, stdin = opts.stdin, kind = "other" }
    local ok, payload = pcall(vim.json.decode, opts.stdin or "", { luanil = { object = true, array = true } })
    call.payload = ok and payload or nil
    local i_call = nil
    local i_do = nil
    for i, part in ipairs(cmd) do
      if part == "call" and cmd[i - 1] == "api" then
        i_call = i
      elseif part == "do" then
        i_do = i
      end
    end
    if i_call ~= nil then
      call.kind = "call"
      call.method = cmd[#cmd - 1]
      if call.method == "block.method" and type(call.payload) == "table" then
        call.block_method = call.payload.method
        call.block_id = call.payload.block_id
      end
    elseif i_do ~= nil then
      call.kind = "do"
      -- rex do --json -s B -b B ACTION --args -
      call.action = cmd[#cmd - 2]
    end
    table.insert(fake.calls, call)
    local r = responder(call) or { code = 0, stdout = "{}", stderr = "" }
    in_fast_event(function()
      on_exit({ code = r.code or 0, signal = r.signal or 0, stdout = r.stdout or "", stderr = r.stderr or "" })
    end)
    return { kill = function() end }
  end
  return runner, fake
end

---Read a fixture file under tests/fixtures.
---@param name string
---@return string
function M.fixture(name)
  local data = M.read("tests/fixtures/" .. name)
  assert(data ~= nil, "missing fixture " .. name)
  return data
end

---Fixture lines (JSONL), without the empty last line.
---@param name string
---@return string[]
function M.fixture_lines(name)
  local lines = vim.split(M.fixture(name), "\n", { plain = true })
  if lines[#lines] == "" then
    table.remove(lines)
  end
  return lines
end

return M
