local h = dofile("tests/helpers.lua")
local bridge = require("rex-bridge")
local rex = require("rex-bridge.rex")

describe("rex-bridge.detect", function()
  it("is off and quiet outside Rex", function()
    local d = bridge.detect(nil, "/usr/local/bin/rex")
    assert.is_false(d.enabled)
    assert.are.equal("info", d.severity)
    assert.matches("REX_BLOCK is not set", d.reason)
    assert.is_false(bridge.detect("", "/usr/local/bin/rex").enabled)
  end)

  it("is off with an error when REX_BLOCK is set but rex is missing", function()
    local d = bridge.detect("block:01a2-ff", "")
    assert.is_false(d.enabled)
    assert.are.equal("error", d.severity)
    assert.matches("rex is not on PATH", d.reason)
  end)

  it("is off with an error when REX_BLOCK is not a block id", function()
    local d = bridge.detect("session:01a2", "/usr/local/bin/rex")
    assert.is_false(d.enabled)
    assert.are.equal("error", d.severity)
  end)

  it("is on when REX_BLOCK is set and rex is found", function()
    local d = bridge.detect("block:01a2-ff", "/usr/local/bin/rex")
    assert.is_true(d.enabled)
    assert.are.equal("block:01a2-ff", d.block)
    assert.are.equal("/usr/local/bin/rex", d.bin)
  end)
end)

describe("rex-bridge.setup", function()
  local saved_block, saved_path

  before_each(function()
    saved_block = vim.env.REX_BLOCK
    saved_path = vim.env.PATH
  end)

  after_each(function()
    -- A setup() outside Rex stops the stream, removes the keys and resets the caches.
    vim.env.REX_BLOCK = nil
    bridge.setup({})
    vim.env.REX_BLOCK = saved_block
    vim.env.PATH = saved_path
    rex.reset()
  end)

  ---A PATH dir holding an executable fake `rex` (never run by these tests).
  ---@return string dir
  local function fake_rex_dir()
    local dir = h.scratch_dir("bin")
    local bin = dir .. "/rex"
    h.write(bin, "#!/bin/sh\nexit 99\n")
    assert(vim.uv.fs_chmod(bin, 493))
    return dir
  end

  it("turns Rex features on when REX_BLOCK is set and rex is on PATH", function()
    local dir = fake_rex_dir()
    vim.env.PATH = dir
    vim.env.REX_BLOCK = "block:01a20a62-5a24-7320-a7ce-a65f4c07aca6"
    local notes, restore = h.capture_notify()
    local ok, errs = bridge.setup({})
    restore()

    assert.is_true(ok)
    assert.is_nil(errs)
    assert.are.same({}, notes)
    local status = bridge.status()
    assert.is_true(status.setup_done)
    assert.is_true(status.rex.enabled)
    assert.are.equal(dir .. "/rex", status.rex.bin)
    assert.is_true(rex.is_configured())
    assert.are.equal("block:01a20a62-5a24-7320-a7ce-a65f4c07aca6", rex.get_config().block)
  end)

  it("keeps Rex features off, without notifying, outside Rex", function()
    vim.env.PATH = fake_rex_dir()
    vim.env.REX_BLOCK = nil
    local notes, restore = h.capture_notify()
    local ok = bridge.setup({})
    restore()

    assert.is_true(ok)
    assert.are.same({}, notes)
    assert.is_false(bridge.status().rex.enabled)
    assert.is_false(rex.is_configured())
  end)

  it("writes no log line outside Rex at the default level (the plugin loads at every start)", function()
    vim.env.PATH = fake_rex_dir()
    vim.env.REX_BLOCK = nil
    local log = require("rex-bridge.log")
    local before = h.read(log.file())
    assert.is_true(bridge.setup({}))
    assert.are.equal("info", log.get_level())
    assert.are.equal(before, h.read(log.file()))
  end)

  it("notifies ERROR and keeps Rex off when REX_BLOCK is set but rex is missing", function()
    vim.env.PATH = h.scratch_dir("empty-bin")
    vim.env.REX_BLOCK = "block:01a20a62-5a24-7320-a7ce-a65f4c07aca6"
    local notes, restore = h.capture_notify()
    local ok = bridge.setup({})
    restore()

    assert.is_true(ok)
    assert.are.equal(1, #notes)
    assert.are.equal(vim.log.levels.ERROR, notes[1].level)
    assert.matches("rex is not on PATH", notes[1].msg)
    assert.is_false(rex.is_configured())
  end)

  it("returns the config errors, notifies ERROR once and keeps Rex off", function()
    vim.env.PATH = fake_rex_dir()
    vim.env.REX_BLOCK = "block:01a20a62-5a24-7320-a7ce-a65f4c07aca6"
    local notes, restore = h.capture_notify()
    local ok, errs = bridge.setup({ log_level = "loud", nope = true })
    restore()

    assert.is_false(ok)
    assert.are.equal(2, #errs)
    assert.are.equal(1, #notes)
    assert.matches("invalid setup%(%) options", notes[1].msg)
    assert.are.same(errs, bridge.status().config_errors)
    assert.is_false(rex.is_configured())
  end)

  it("a second setup() replaces the first", function()
    vim.env.PATH = fake_rex_dir()
    vim.env.REX_BLOCK = "block:01a20a62-5a24-7320-a7ce-a65f4c07aca6"
    assert.is_true(bridge.setup({}))
    assert.is_true(rex.is_configured())
    vim.env.REX_BLOCK = nil
    assert.is_true(bridge.setup({}))
    assert.is_false(rex.is_configured())
  end)
end)

describe("rex-bridge.setup keys, stream and :RexBridge", function()
  local saved_block, saved_path, saved_leader
  local BLOCK = "block:01a20a62-5a24-7320-a7ce-a65f4c07aca6"

  before_each(function()
    saved_block = vim.env.REX_BLOCK
    saved_path = vim.env.PATH
    saved_leader = vim.g.mapleader
    vim.g.mapleader = " "
  end)

  after_each(function()
    vim.env.REX_BLOCK = nil
    bridge.setup({})
    vim.env.REX_BLOCK = saved_block
    vim.env.PATH = saved_path
    -- Before the leader is restored: <leader> expands when the key is deleted.
    pcall(vim.keymap.del, "n", "<leader>as")
    vim.g.mapleader = saved_leader
    rex.reset()
    vim.cmd("silent! %bwipeout!")
  end)

  ---A PATH dir with a fake `rex` that logs its argv; `rex events` waits until killed,
  ---every other call prints {}. Never the real rex.
  ---@return string dir
  ---@return string log_path
  local function logging_rex()
    local dir = h.scratch_dir("logbin")
    local log_path = dir .. "/argv.log"
    local bin = dir .. "/rex"
    h.write(
      bin,
      table.concat({
        "#!/bin/sh",
        'printf "%s\\n" "$*" >> "' .. log_path .. '"',
        'case " $* " in *" events "*) exec /bin/sleep 30 ;; esac',
        "printf '{}'",
        "",
      }, "\n")
    )
    assert(vim.uv.fs_chmod(bin, 493))
    return dir, log_path
  end

  ---@param lhs string
  ---@param mode string
  ---@return table
  local function map_of(lhs, mode)
    return vim.fn.maparg(lhs, mode, false, true)
  end

  it("inside Rex sets <leader>as, <leader>aj and the send keys, and no key for unbuilt features", function()
    local dir = logging_rex()
    vim.env.PATH = dir
    vim.env.REX_BLOCK = BLOCK
    assert.is_true(bridge.setup({}))
    assert.are.equal("Agent picker (Claude)", map_of("<leader>as", "n").desc)
    assert.are.equal("Jump to Claude", map_of("<leader>aj", "n").desc)
    for _, key in ipairs({ "aa", "aA", "at" }) do
      assert.is_not_nil(map_of("<leader>" .. key, "n").desc, key)
    end
    for _, key in ipairs({ "ao", "ah", "ac", "ad" }) do
      assert.are.same({}, map_of("<leader>" .. key, "n"), key)
    end
    assert.are.equal("Send to Claude (draft)", map_of("<leader>aa", "x").desc)
    assert.are.equal("Send to Claude (draft)", map_of("<leader>aa", "n").desc)
    assert.are.equal("Send to Claude, then jump", map_of("<leader>aA", "x").desc)
    assert.are.equal("Send exact text to Claude", map_of("<leader>at", "x").desc)
    assert.are.same({}, bridge.status().keys.skipped)
  end)

  it("outside Rex sets no <leader>a key", function()
    vim.env.PATH = (logging_rex())
    vim.env.REX_BLOCK = nil
    assert.is_true(bridge.setup({}))
    assert.are.same({}, map_of("<leader>as", "n"))
    assert.are.same({}, map_of("<leader>aj", "n"))
    assert.is_nil(bridge.status().keys)
  end)

  it("<leader>a + a never falls through to Neovim's `a` (insert mode)", function()
    vim.env.PATH = (logging_rex())
    vim.env.REX_BLOCK = BLOCK
    assert.is_true(bridge.setup({}))
    vim.cmd.enew()
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "hello" })
    local notes, restore = h.capture_notify()
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(" aa", true, false, true), "x", false)
    restore()
    assert.are.equal("n", vim.api.nvim_get_mode().mode)
    assert.are.same({ "hello" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
    assert.are.equal(1, #notes)
    -- On a buffer that is no file, <leader>aa explains what to do.
    assert.matches("this buffer is not a file", notes[1].msg)
  end)

  it("leaves a <leader>a key that someone else mapped alone", function()
    vim.env.PATH = (logging_rex())
    vim.env.REX_BLOCK = BLOCK
    vim.keymap.set("n", "<leader>as", "<Nop>", { desc = "user's own" })
    assert.is_true(bridge.setup({}))
    assert.are.equal("user's own", map_of("<leader>as", "n").desc)
    assert.are.same({ "n <leader>as" }, bridge.status().keys.skipped)
    assert.are.equal("Jump to Claude", map_of("<leader>aj", "n").desc)
  end)

  it("a second setup() keeps a <leader>a key that someone remapped after the first", function()
    vim.env.PATH = (logging_rex())
    vim.env.REX_BLOCK = BLOCK
    assert.is_true(bridge.setup({}))
    assert.are.equal("Agent picker (Claude)", map_of("<leader>as", "n").desc)
    -- e.g. the user's keymaps.lua, which LazyVim loads at VeryLazy (after setup()).
    vim.keymap.set("n", "<leader>as", "<Nop>", { desc = "user's later map" })
    assert.is_true(bridge.setup({})) -- :Lazy reload rex-bridge
    assert.are.equal("user's later map", map_of("<leader>as", "n").desc)
    assert.are.same({ "n <leader>as" }, bridge.status().keys.skipped)
    assert.are.equal("Jump to Claude", map_of("<leader>aj", "n").desc, "our own keys are set again")
  end)

  it("keymaps = false sets no key but still the <Plug> mappings", function()
    vim.env.PATH = (logging_rex())
    vim.env.REX_BLOCK = BLOCK
    assert.is_true(bridge.setup({ keymaps = false }))
    assert.are.same({}, map_of("<leader>aj", "n"))
    assert.are.same({}, map_of("<leader>aa", "x"))
    assert.is_nil(bridge.status().keys)
    assert.are.equal("Jump to Claude", map_of("<Plug>(RexBridgeJump)", "n").desc)
    assert.are.equal("Send to Claude (draft)", map_of("<Plug>(RexBridgeSend)", "x").desc)
  end)

  it("defines every <Plug> mapping with the same callback as its default key", function()
    vim.env.PATH = (logging_rex())
    vim.env.REX_BLOCK = BLOCK
    assert.is_true(bridge.setup({}))
    local pairs_ = {
      { "RexBridgeSend", "<leader>aa", { "n", "x" } },
      { "RexBridgeSendJump", "<leader>aA", { "n", "x" } },
      { "RexBridgeSendText", "<leader>at", { "n", "x" } },
      { "RexBridgePick", "<leader>as", { "n" } },
      { "RexBridgeJump", "<leader>aj", { "n" } },
    }
    for _, p in ipairs(pairs_) do
      for _, mode in ipairs(p[3]) do
        local plug = map_of("<Plug>(" .. p[1] .. ")", mode)
        local key = map_of(p[2], mode)
        assert.is_not_nil(plug.callback, mode .. " " .. p[1])
        assert.is_true(rawequal(plug.callback, key.callback), mode .. " " .. p[1])
      end
    end
    assert.are.same({}, map_of("<Plug>(RexBridgePick)", "x"))
  end)

  it("a setup() outside Rex removes the <Plug> mappings", function()
    vim.env.PATH = (logging_rex())
    vim.env.REX_BLOCK = BLOCK
    assert.is_true(bridge.setup({}))
    assert.is_not_nil(map_of("<Plug>(RexBridgeSend)", "n").callback)
    vim.env.REX_BLOCK = nil
    assert.is_true(bridge.setup({}))
    for _, name in ipairs({
      "RexBridgeSend",
      "RexBridgeSendJump",
      "RexBridgeSendText",
      "RexBridgePick",
      "RexBridgeJump",
    }) do
      assert.are.same({}, map_of("<Plug>(" .. name .. ")", "n"), name)
    end
    assert.are.same({}, map_of("<Plug>(RexBridgeSend)", "x"))
  end)

  it("keymaps = { prefix } puts the keys under that prefix", function()
    vim.env.PATH = (logging_rex())
    vim.env.REX_BLOCK = BLOCK
    assert.is_true(bridge.setup({ keymaps = { prefix = "<leader>c" } }))
    assert.are.equal("Agent picker (Claude)", map_of("<leader>cs", "n").desc)
    assert.are.equal("Send to Claude (draft)", map_of("<leader>ca", "x").desc)
    assert.are.same({}, map_of("<leader>as", "n"))
    assert.is_true(vim.tbl_contains(bridge.status().keys.set, "n <leader>cj"))
    -- A second setup() with the default prefix removes the old keys.
    assert.is_true(bridge.setup({}))
    assert.are.same({}, map_of("<leader>cs", "n"))
    assert.are.equal("Agent picker (Claude)", map_of("<leader>as", "n").desc)
  end)

  describe("which-key group", function()
    local added, saved_wk

    before_each(function()
      added = {}
      saved_wk = package.loaded["which-key"]
      package.loaded["which-key"] = {
        add = function(spec)
          table.insert(added, spec)
        end,
      }
    end)

    after_each(function()
      package.loaded["which-key"] = saved_wk
    end)

    it("is named at the prefix when a key was set", function()
      vim.env.PATH = (logging_rex())
      vim.env.REX_BLOCK = BLOCK
      assert.is_true(bridge.setup({ keymaps = { prefix = "<leader>c" } }))
      assert.are.equal(1, #added)
      assert.are.equal("<leader>c", added[1][1][1])
      assert.are.equal("agent", added[1][1].group)
    end)

    it("is not added when every key was already mapped by someone else", function()
      vim.env.PATH = (logging_rex())
      vim.env.REX_BLOCK = BLOCK
      local taken = {}
      for _, k in ipairs({
        { "n", "s" },
        { "n", "j" },
        { "n", "a" },
        { "x", "a" },
        { "n", "A" },
        { "x", "A" },
        { "n", "t" },
        { "x", "t" },
      }) do
        vim.keymap.set(k[1], "<leader>q" .. k[2], "<Nop>")
        table.insert(taken, k)
      end
      assert.is_true(bridge.setup({ keymaps = { prefix = "<leader>q" } }))
      assert.are.same({}, bridge.status().keys.set)
      assert.are.equal(8, #bridge.status().keys.skipped)
      assert.are.equal(0, #added)
      for _, k in ipairs(taken) do
        vim.keymap.del(k[1], "<leader>q" .. k[2])
      end
    end)

    it("is not added with keymaps = false", function()
      vim.env.PATH = (logging_rex())
      vim.env.REX_BLOCK = BLOCK
      assert.is_true(bridge.setup({ keymaps = false }))
      assert.are.equal(0, #added)
    end)
  end)

  it("runs state.cleanup_stale once, deferred, inside Rex only", function()
    local state = require("rex-bridge.state")
    local saved_fn, saved_delay = state.cleanup_stale, bridge.CLEANUP_DELAY_MS
    local calls = 0
    state.cleanup_stale = function()
      calls = calls + 1
      return 0, nil
    end
    bridge.CLEANUP_DELAY_MS = 20
    vim.env.PATH = (logging_rex())
    vim.env.REX_BLOCK = nil
    assert.is_true(bridge.setup({}))
    vim.wait(100)
    assert.are.equal(0, calls, "never outside Rex")
    vim.env.REX_BLOCK = BLOCK
    assert.is_true(bridge.setup({}))
    assert.are.equal(0, calls, "deferred, not during setup()")
    assert.is_true(h.wait_for(function()
      return calls == 1
    end, 1000))
    vim.wait(100)
    assert.are.equal(1, calls, "once")
    state.cleanup_stale, bridge.CLEANUP_DELAY_MS = saved_fn, saved_delay
  end)

  it("a cleanup scheduled by a replaced setup() does nothing; a cleanup error is logged as warn", function()
    local state = require("rex-bridge.state")
    local log = require("rex-bridge.log")
    local saved_fn, saved_delay = state.cleanup_stale, bridge.CLEANUP_DELAY_MS
    local calls = 0
    state.cleanup_stale = function()
      calls = calls + 1
      return nil, { code = "io", msg = "cannot list the STATE dir" }
    end
    bridge.CLEANUP_DELAY_MS = 20
    vim.env.PATH = (logging_rex())
    vim.env.REX_BLOCK = BLOCK
    assert.is_true(bridge.setup({}))
    vim.env.REX_BLOCK = nil
    assert.is_true(bridge.setup({})) -- replaces the first before its cleanup ran
    vim.wait(100)
    assert.are.equal(0, calls)
    vim.env.REX_BLOCK = BLOCK
    local notes, restore = h.capture_notify()
    assert.is_true(bridge.setup({}))
    assert.is_true(h.wait_for(function()
      return calls == 1
    end, 1000))
    restore()
    assert.are.same({}, notes, "a failed cleanup is logged, not shown")
    assert.matches("stale STATE cleanup failed.*cannot list the STATE dir", h.read(log.file()))
    state.cleanup_stale, bridge.CLEANUP_DELAY_MS = saved_fn, saved_delay
  end)

  it("a cleanup that removed some files but failed on others logs the error", function()
    local state = require("rex-bridge.state")
    local log = require("rex-bridge.log")
    local saved_fn, saved_delay = state.cleanup_stale, bridge.CLEANUP_DELAY_MS
    local calls = 0
    state.cleanup_stale = function()
      calls = calls + 1
      return 2, { code = "io", msg = "remove /x/target-1.json: EACCES" }
    end
    bridge.CLEANUP_DELAY_MS = 20
    vim.env.PATH = (logging_rex())
    vim.env.REX_BLOCK = BLOCK
    local notes, restore = h.capture_notify()
    assert.is_true(bridge.setup({}))
    assert.is_true(h.wait_for(function()
      return calls == 1
    end, 1000))
    restore()
    state.cleanup_stale, bridge.CLEANUP_DELAY_MS = saved_fn, saved_delay
    assert.are.same({}, notes, "logged, not shown")
    local text = h.read(log.file())
    assert.matches("stale STATE cleanup failed", text)
    assert.matches("remove /x/target%-1%.json: EACCES", text)
  end)

  it("setup() runs no rex itself; the event stream and the first scan start after it", function()
    local dir, log_path = logging_rex()
    vim.env.PATH = dir
    vim.env.REX_BLOCK = BLOCK
    assert.is_true(bridge.setup({}))
    assert.is_nil(h.read(log_path), "no rex process during setup()")
    if vim.v.vim_did_enter == 0 then
      -- Specs run from a -c command, before VimEnter; fire only our start autocmd.
      vim.api.nvim_exec_autocmds("VimEnter", { group = "RexBridgeStart", modeline = false })
    end
    vim.wait(30)
    assert.is_true(h.wait_for(function()
      local text = h.read(log_path) or ""
      return text:find("events", 1, true) ~= nil and text:find("session.view", 1, true) ~= nil
    end, 3000))
    local text = h.read(log_path)
    assert.matches("%-%-autostart=false events %-s " .. BLOCK:gsub("%-", "%%-") .. " %-%-json", text)
    assert.are.equal("up", (require("rex-bridge.watch").status()))
  end)

  it("learns its own window from the first scan, so a window_closed for it restarts the stream", function()
    -- The recorded view: our block (OWN) sits in window ef4e2923.
    local own = "block:01a25264-6aa0-7c25-ba6b-0bf53551e402"
    local own_window = "window:01a25264-6abe-7c58-b7d3-7f49ef4e2923"
    local dir = h.scratch_dir("winbin")
    local log_path = dir .. "/argv.log"
    local view_path = dir .. "/view.json"
    h.write(view_path, h.fixture("view_rev31.json"))
    local closed = '{"type":"session_event","payload":{"session_id":"session:x","event":{"type":"window_closed","payload":{"window_id":"'
      .. own_window
      .. '"}}}}'
    -- Fake rex: the FIRST `rex events` prints window_closed for our window after 1 s
    -- (the first scan is done by then); every stream then waits until killed.
    h.write(
      dir .. "/rex",
      table.concat({
        "#!/bin/sh",
        'printf "%s\\n" "$*" >> "' .. log_path .. '"',
        'case " $* " in',
        '  *" events "*)',
        '    if [ ! -f "'
          .. dir
          .. '/printed" ]; then : > "'
          .. dir
          .. "/printed\"; /bin/sleep 1; printf '%s\\n' '"
          .. closed
          .. "'; fi",
        "    exec /bin/sleep 30 ;;",
        '  *" session.view "*) /bin/cat "' .. view_path .. '"; exit 0 ;;',
        "esac",
        "printf '{}'",
        "",
      }, "\n")
    )
    assert(vim.uv.fs_chmod(dir .. "/rex", 493))
    vim.env.PATH = dir
    vim.env.REX_BLOCK = own
    assert.is_true(bridge.setup({}))
    if vim.v.vim_did_enter == 0 then
      vim.api.nvim_exec_autocmds("VimEnter", { group = "RexBridgeStart", modeline = false })
    end
    local agents = require("rex-bridge.agents")
    assert.is_true(h.wait_for(function()
      return agents.own_window() == own_window
    end, 3000))
    ---@return string[]
    local function argv_lines()
      return vim.split(h.read(log_path) or "", "\n", { trimempty = true })
    end
    assert.is_true(
      h.wait_for(function()
        local n = 0
        for _, line in ipairs(argv_lines()) do
          if line:find(" events ", 1, true) then
            n = n + 1
          end
        end
        return n == 2
      end, 4000),
      table.concat(argv_lines(), "\n")
    )
    -- Before the second stream: the first scan's session.view and the restart
    -- check's session.view. (The first scan and the first stream start together, so
    -- their argv lines may come in either order; the resync scan runs 150 ms after
    -- the second stream started.)
    local streams, views_before_second = 0, 0
    for _, line in ipairs(argv_lines()) do
      if line:find(" events ", 1, true) then
        streams = streams + 1
      elseif streams < 2 and line:find("session.view", 1, true) then
        views_before_second = views_before_second + 1
      end
    end
    assert.are.equal(2, views_before_second, "scan + restart check before the second stream")
    assert.are.equal("up", (require("rex-bridge.watch").status()))
  end)

  it(":RexBridge status says why there are no keys outside Rex", function()
    vim.env.PATH = (logging_rex())
    vim.env.REX_BLOCK = nil
    assert.is_true(bridge.setup({}))
    local lines = require("rex-bridge.command").status_lines()
    assert.matches("Rex features are off %(REX_BLOCK is not set", lines[1])
    assert.matches("keys: none", lines[2])
    assert.are.equal(2, vim.fn.exists(":RexBridge"))
  end)

  it(":RexBridge status inside Rex shows the stream, target, agents and keys", function()
    vim.env.PATH = (logging_rex())
    vim.env.REX_BLOCK = BLOCK
    assert.is_true(bridge.setup({}))
    local lines = require("rex-bridge.command").status_lines()
    assert.matches("Rex features on %(" .. BLOCK:gsub("%-", "%%-"), lines[1])
    assert.matches("^event stream: ", lines[2])
    assert.are.equal("target: none", lines[3])
    assert.matches("^keys: n <leader>as", lines[#lines])
  end)

  it(":RexBridge status marks held text that may already have reached Claude", function()
    vim.env.PATH = (logging_rex())
    vim.env.REX_BLOCK = BLOCK
    assert.is_true(bridge.setup({}))
    local send = require("rex-bridge.send")
    local saved_held = send.held
    send.held = function()
      return {
        { src = "a.lua:1", reason = "the paste failed (timeout): slow", unsure = true },
        { src = "b.lua:2", reason = "lock busy", unsure = false },
      }
    end
    local lines = require("rex-bridge.command").status_lines()
    send.held = saved_held
    local text = table.concat(lines, "\n")
    assert.matches("held a%.lua:1: the paste failed %(timeout%): slow %(may already be in Claude's prompt%)", text)
    assert.matches("held b%.lua:2: lock busy\n", text)
  end)
end)

describe("rex-bridge public API", function()
  it("has a version", function()
    assert.are.equal("0.1.0", bridge.VERSION)
  end)

  it("setup() on Neovim older than 0.10 notifies one error and changes nothing", function()
    local original_has = vim.fn.has
    vim.fn.has = function(feature)
      if feature == "nvim-0.10" then
        return 0
      end
      return original_has(feature)
    end
    local before = bridge.status()
    local notes, restore = h.capture_notify()
    local ok, errs = bridge.setup({})
    restore()
    vim.fn.has = original_has
    assert.is_false(ok)
    assert.are.same({ "rex-bridge needs Neovim 0.10 or newer" }, errs)
    assert.are.equal(1, #notes)
    assert.are.equal(vim.log.levels.ERROR, notes[1].level)
    assert.are.equal("rex-bridge needs Neovim 0.10 or newer", notes[1].msg)
    assert.are.same(before, bridge.status())
  end)

  it("panel(name) delegates to rex-bridge.panels.show", function()
    local panels = require("rex-bridge.panels")
    local saved = panels.show
    local got = {}
    panels.show = function(name)
      table.insert(got, name)
    end
    bridge.panel("lazygit")
    panels.show = saved
    assert.are.same({ "lazygit" }, got)
  end)

  it("panel(name) outside Rex: a non-lazygit panel says it needs Rex", function()
    rex.reset()
    local notes, restore = h.capture_notify()
    bridge.panel("claude")
    restore()
    assert.are.equal(1, #notes)
    assert.matches("the claude panel needs Rex", notes[1].msg)
  end)

  it("statusline() returns the lualine component", function()
    local c = bridge.statusline()
    assert.are.equal("function", type(c[1]))
    assert.are.equal("function", type(c.cond))
    assert.are.equal("function", type(c.color))
    rex.reset()
    assert.is_false(c.cond())
    assert.are.equal("", c[1]())
  end)
end)

describe("plugin/rex-bridge.lua", function()
  local saved_bridge, saved_loaded

  ---@return string
  local function run_status()
    return vim.api.nvim_exec2("RexBridge status", { output = true }).output
  end

  local function drop_command()
    if vim.fn.exists(":RexBridge") == 2 then
      vim.api.nvim_del_user_command("RexBridge")
    end
  end

  before_each(function()
    saved_bridge = package.loaded["rex-bridge"]
    saved_loaded = vim.g.loaded_rex_bridge
    -- As if Neovim just started: no setup() yet, no command, plugin file not sourced.
    package.loaded["rex-bridge"] = nil
    vim.g.loaded_rex_bridge = nil
    drop_command()
  end)

  after_each(function()
    package.loaded["rex-bridge"] = saved_bridge
    vim.g.loaded_rex_bridge = saved_loaded
    rex.reset()
    -- The other specs expect the command that setup() creates.
    require("rex-bridge.command").create()
  end)

  it("defines :RexBridge; status works before setup() and starts nothing", function()
    vim.cmd.source("plugin/rex-bridge.lua")
    assert.are.equal(2, vim.fn.exists(":RexBridge"))
    assert.are.equal(1, vim.g.loaded_rex_bridge)
    assert.matches("setup%(%) has not run", run_status())
    assert.is_false(require("rex-bridge").status().setup_done)
    assert.is_false(rex.is_configured())
    assert.are.same({ "pick" }, vim.fn.getcompletion("RexBridge pi", "cmdline"))
  end)

  it("a subcommand that needs Rex says so before setup()", function()
    vim.cmd.source("plugin/rex-bridge.lua")
    local notes, restore = h.capture_notify()
    vim.cmd("RexBridge pick")
    restore()
    assert.are.equal(1, #notes)
    assert.matches("Rex features are off: pick needs a Rex pane", notes[1].msg)
  end)

  it("an unknown subcommand is reported as unknown, also outside Rex", function()
    vim.cmd.source("plugin/rex-bridge.lua")
    local notes, restore = h.capture_notify()
    vim.cmd("RexBridge nope")
    restore()
    assert.are.equal(1, #notes)
    assert.matches('unknown subcommand "nope"', notes[1].msg)
  end)

  it("setup() afterwards replaces the command without an error", function()
    vim.cmd.source("plugin/rex-bridge.lua")
    local saved_block = vim.env.REX_BLOCK
    vim.env.REX_BLOCK = nil
    local ok = require("rex-bridge").setup({})
    vim.env.REX_BLOCK = saved_block
    assert.is_true(ok)
    assert.are.equal(2, vim.fn.exists(":RexBridge"))
    assert.matches("Rex features are off", run_status())
  end)

  it("is a no-op when sourced twice or when setup() already made the command", function()
    vim.cmd.source("plugin/rex-bridge.lua")
    drop_command()
    vim.cmd.source("plugin/rex-bridge.lua")
    assert.are.equal(0, vim.fn.exists(":RexBridge"), "guarded by vim.g.loaded_rex_bridge")
    vim.g.loaded_rex_bridge = nil
    require("rex-bridge.command").create()
    vim.cmd.source("plugin/rex-bridge.lua")
    assert.are.equal(2, vim.fn.exists(":RexBridge"))
  end)
end)
