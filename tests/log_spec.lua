local h = dofile("tests/helpers.lua")
local log = require("rex-bridge.log")

describe("log", function()
  local path

  before_each(function()
    path = log.file()
    os.remove(path)
    assert.is_true(log.set_level("info"))
  end)

  it("writes to REX_BRIDGE_STATE/rex-bridge.log during tests", function()
    assert.are.equal(vim.env.REX_BRIDGE_STATE .. "/rex-bridge.log", path)
  end)

  it("writes one line with level, message and JSON fields", function()
    log.warn("lock busy", { name = "abc" })
    local content = h.read(path)
    assert.matches('^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ WARN lock busy {"name":"abc"}\n$', content)
  end)

  it("writes paths with plain slashes on every Neovim (0.10's encoder writes \\/)", function()
    log.warn("cleanup failed", { err = "remove /x/a.json", raw = "a\\/b" })
    local line = h.read(path)
    assert.is_not_nil(line:find('"err":"remove /x/a.json"', 1, true), line)
    -- An escaped backslash before a slash stays escaped: the JSON still decodes to "a\/b".
    assert.is_not_nil(line:find('"raw":"a\\\\/b"', 1, true), line)
    local fields = vim.json.decode(line:match("({.*})\n$"))
    assert.are.equal("a\\/b", fields.raw)
  end)

  it("drops lines below the configured level", function()
    log.debug("hidden")
    log.info("shown")
    local content = h.read(path)
    assert.is_nil(content:find("hidden", 1, true))
    assert.is_not_nil(content:find("INFO shown", 1, true))
  end)

  it("rejects an unknown level", function()
    local ok, err = log.set_level("loud")
    assert.is_false(ok)
    assert.matches("unknown log level", err)
    assert.are.equal("info", log.get_level())
  end)

  it("notify logs and calls vim.notify with a one-line message", function()
    local notes, restore = h.capture_notify()
    log.notify("error", "rex not found")
    restore()
    assert.are.same({ { msg = "rex-bridge: rex not found", level = vim.log.levels.ERROR } }, notes)
    assert.is_not_nil(h.read(path):find("ERROR rex not found", 1, true))
  end)

  it("is safe in a fast event: notify is deferred to the main loop", function()
    local notes, restore = h.capture_notify()
    local timer = assert(vim.uv.new_timer())
    timer:start(0, 0, function()
      timer:close()
      log.notify("warn", "from a luv callback")
    end)
    assert.is_true(h.wait_for(function()
      return #notes == 1
    end))
    restore()
    assert.are.equal("rex-bridge: from a luv callback", notes[1].msg)
  end)
end)

describe("log write failures", function()
  local saved_state

  before_each(function()
    saved_state = vim.env.REX_BRIDGE_STATE
    log._reset_write_error()
  end)

  after_each(function()
    vim.env.REX_BRIDGE_STATE = saved_state
    log._reset_write_error()
  end)

  it("notifies once and keeps the error for :checkhealth when the dir cannot be made", function()
    -- A regular file where the log dir should be: mkdir_p fails.
    local not_a_dir = h.scratch_dir("logfail") .. "/file"
    h.write(not_a_dir, "x")
    vim.env.REX_BRIDGE_STATE = not_a_dir
    local notes, restore = h.capture_notify()
    log.error("first")
    log.error("second")
    restore()
    assert.are.equal(1, #notes)
    assert.are.equal(vim.log.levels.ERROR, notes[1].level)
    assert.matches("^rex%-bridge: cannot write log: .*not a directory", notes[1].msg)
    assert.is_not_nil(log.last_write_error)
    assert.matches("not a directory", log.last_write_error)
  end)

  it("reports an error that only shows up when close() flushes", function()
    local original_open = io.open
    -- selene: allow(incorrect_standard_library_use)
    io.open = function()
      return {
        write = function(self)
          return self
        end,
        close = function()
          return nil, "No space left on device"
        end,
      }
    end
    local notes, restore = h.capture_notify()
    local ok, err = pcall(log.error, "buffered")
    -- selene: allow(incorrect_standard_library_use)
    io.open = original_open
    restore()
    assert.is_true(ok, tostring(err))
    assert.are.equal("No space left on device", log.last_write_error)
    assert.are.equal(1, #notes)
  end)
end)

describe("log rotation and the log dir", function()
  local saved_state, saved_max, path

  before_each(function()
    saved_state = vim.env.REX_BRIDGE_STATE
    saved_max = log.MAX_BYTES
    vim.env.REX_BRIDGE_STATE = h.scratch_dir("logrot")
    log._reset_dir_cache()
    log._reset_write_error()
    log.last_rotate_error = nil
    path = log.file()
    assert.is_true(log.set_level("info"))
  end)

  after_each(function()
    vim.env.REX_BRIDGE_STATE = saved_state
    log.MAX_BYTES = saved_max
    log._reset_dir_cache()
    log._reset_write_error()
    log.last_rotate_error = nil
  end)

  it("defaults to a 1 MiB cap", function()
    assert.are.equal(1048576, saved_max)
  end)

  it("moves a log over the cap to <path>.1, replacing an old .1, and starts fresh", function()
    local big = string.rep("x", 1048577)
    h.write(path, big)
    h.write(path .. ".1", "older generation")
    log.warn("after rotation")
    assert.are.equal(big, h.read(path .. ".1"))
    assert.matches("^%S+ WARN after rotation\n$", h.read(path))
  end)

  it("does not rotate a log at or under the cap", function()
    log.MAX_BYTES = 64
    h.write(path, string.rep("y", 64))
    log.info("small")
    assert.is_nil(vim.uv.fs_stat(path .. ".1"))
    assert.matches("^" .. string.rep("y", 64) .. "%S+ INFO small\n$", h.read(path))
  end)

  it("keeps appending to the old file when the rename fails, and says so once", function()
    log.MAX_BYTES = 8
    h.write(path, "0123456789")
    local real_rename = vim.uv.fs_rename
    vim.uv.fs_rename = function()
      return nil, "EACCES: permission denied", "EACCES"
    end
    log.info("one")
    log.info("two")
    vim.uv.fs_rename = real_rename
    local content = h.read(path)
    assert.is_nil(vim.uv.fs_stat(path .. ".1"))
    local _, notes = content:gsub("cannot rotate the log", "")
    assert.are.equal(1, notes)
    assert.is_not_nil(content:find("INFO one", 1, true))
    assert.is_not_nil(content:find("INFO two", 1, true))
    assert.are.equal("EACCES: permission denied", log.last_rotate_error)
    assert.is_nil(log.last_write_error)
  end)

  it("creates the log dir once per session, not on every line", function()
    local state = require("rex-bridge.state")
    local real_mkdir_p = state.mkdir_p
    local calls = 0
    state.mkdir_p = function(dir)
      calls = calls + 1
      return real_mkdir_p(dir)
    end
    log.info("a")
    log.info("b")
    log.info("c")
    state.mkdir_p = real_mkdir_p
    assert.are.equal(1, calls)
  end)

  it("makes the dir again when it was removed after being cached", function()
    log.info("first")
    vim.fn.delete(vim.env.REX_BRIDGE_STATE, "rf")
    log.info("second")
    assert.matches("INFO second", h.read(path))
    assert.is_nil(log.last_write_error)
  end)
end)
