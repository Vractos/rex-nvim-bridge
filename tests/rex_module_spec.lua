-- rex/rex_bridge.lua and rex/snippet.lua, checked from Neovim.
--
-- 1. Source rules: the code of every module file (rex/rex_bridge.lua and
--    rex/rex_bridge/*.lua, comments stripped) never contains "pcall(", "xpcall(",
--    "rex.invoke" or "rex.sleep" (see BAN_RULES below for why); the snippet has its
--    markers and no error( call outside a function (a top-level error() would make
--    Rex reject the user's whole init.lua).
-- 2. The snippet, run against a stub `rex`: no error escapes, a failed require
--    defines the fallback bridge_status.
-- 3. The module's pure logic, run against a stub `rex`. This is NOT a test of Rex
--    behavior (Neovim runs LuaJIT, Rex runs Lua 5.1, and the stub is ours); the real
--    behavior is tested on a scratch server by scripts/test-rex.sh.

local h = dofile("tests/helpers.lua")
local src = dofile("tests/lua_source.lua")

local MODULE_PATH = "rex/rex_bridge.lua"
local SNIPPET_PATH = "rex/snippet.lua"
-- Every file of the module: the main file and its submodules (require "rex_bridge.x"
-- resolves to rex/rex_bridge/x.lua through the snippet's rex/?.lua entry).
local MODULE_FILES = vim.list_extend({ MODULE_PATH }, vim.fn.glob("rex/rex_bridge/*.lua", false, true))
table.sort(MODULE_FILES)
local BANNED = { "pcall(", "xpcall(", "rex.invoke", "rex.sleep" }

---A ban rule: a Lua pattern searched line by line in the module's code.
---@class BanRule
---@field name string
---@field pattern string
---@field blank_strings boolean  search with string contents blanked (true) or kept (false)

-- The plain BANNED strings are easy to get past: `pcall (f)`, `local p = pcall`,
-- `rex["invoke"](...)`, `rex [ 'sleep' ](1)`. These patterns close those gaps
-- (nothing that waits may run inside pcall, xpcall or the invoke function: Rex Lua
-- is 5.1 and cannot yield across them, so a wait there blocks every other Lua action
-- and key bind until it returns; rex.sleep does not exist in config actions). Bare
-- names are searched with strings blanked, so a message text that names them is
-- fine; bracket forms are searched with strings kept.
---@type BanRule[]
local BAN_RULES = {
  { name = "the name pcall", pattern = "%f[%w_]pcall%f[^%w_]", blank_strings = true },
  { name = "the name xpcall", pattern = "%f[%w_]xpcall%f[^%w_]", blank_strings = true },
  { name = "a field named invoke", pattern = "[%.:]%s*invoke%f[^%w_]", blank_strings = true },
  { name = "a field named sleep", pattern = "[%.:]%s*sleep%f[^%w_]", blank_strings = true },
  { name = "a bracket lookup of invoke", pattern = "%[%s*[\"']invoke[\"']%s*%]", blank_strings = false },
  { name = "a bracket lookup of sleep", pattern = "%[%s*[\"']sleep[\"']%s*%]", blank_strings = false },
  { name = "a bracket lookup of pcall", pattern = "%[%s*[\"']x?pcall[\"']%s*%]", blank_strings = false },
}

-- The one allowed hit: bridge_probe READS the type of rex's sleep function to show
-- it is nil in config actions (it exists in `rex do FILE` script mode). It never
-- calls it. Keyed by file,
-- then rule name; the value is the exact trimmed line. The test also fails when this
-- line is gone, so the list cannot go stale.
local BAN_ALLOWED = {
  [MODULE_PATH] = {
    ["a bracket lookup of sleep"] = 'rex_sleep_type = type(rex["sleep"]),',
  },
}

---@param path string
---@return string
local function read(path)
  local text = h.read(path)
  assert(text ~= nil, "cannot read " .. path)
  return text
end

---Line numbers (1-based) of plain-text matches of needle in text.
---@param text string
---@param needle string
---@return integer[]
local function lines_with(text, needle)
  local found = {}
  local n = 0
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    n = n + 1
    if line:find(needle, 1, true) then
      table.insert(found, n)
    end
  end
  return found
end

---Hits of one ban rule in Lua source (comments already stripped by the caller).
---@param code string  comment-free source
---@param rule BanRule
---@return { line: integer, text: string }[]
local function ban_hits(code, rule)
  local searched = rule.blank_strings and src.strip(code, { blank_strings = true }) or code
  local original = vim.split(code, "\n", { plain = true })
  local hits = {}
  local n = 0
  for line in (searched .. "\n"):gmatch("([^\n]*)\n") do
    n = n + 1
    if line:find(rule.pattern) then
      table.insert(hits, { line = n, text = vim.trim(original[n] or "") })
    end
  end
  return hits
end

---Ban hits minus the allowlisted line, plus how often the allowlisted line matched.
---@param path string
---@param code string  comment-free source
---@param rule BanRule
---@return { line: integer, text: string }[] hits
---@return integer allowed_count
local function ban_hits_after_allowlist(path, code, rule)
  local allowed = (BAN_ALLOWED[path] or {})[rule.name]
  local hits = {}
  local allowed_count = 0
  for _, hit in ipairs(ban_hits(code, rule)) do
    if allowed ~= nil and hit.text == allowed then
      allowed_count = allowed_count + 1
    else
      table.insert(hits, hit)
    end
  end
  return hits, allowed_count
end

describe("tests/lua_source.lua", function()
  it("strips line and long comments but keeps strings and line breaks", function()
    local code = 'a = 1 -- pcall(x)\n--[[ pcall(y)\n]] b = "-- not a comment"\n--[==[ x ]==] c = [[ [s] ]]'
    local stripped = src.strip(code)
    assert.are.equal('a = 1 \n\n b = "-- not a comment"\n c = [[ [s] ]]', stripped)
  end)

  it("blanks string contents on request", function()
    assert.are.equal('x("   ")', src.strip('x("end")', { blank_strings = true }))
  end)

  it("finds calls outside functions only", function()
    local code = table.concat({
      "error('a')", -- 1: top level
      "do", -- 2
      "  if x then error 'b' end", -- 3: top level inside do/if
      "  local f = function() error('c') end", -- 4: inside a function
      "  t.error('d'); t:error('e')", -- 5: field and method calls
      "end", -- 6
      "local function g() for i = 1, 2 do error('f') end end", -- 7: inside a function
      "repeat error{} until true", -- 8: top level
    }, "\n")
    assert.are.same({ 1, 3, 8 }, src.calls_outside_functions(code, "error"))
  end)

  it("raises on unbalanced source", function()
    assert.has_error(function()
      src.calls_outside_functions("do if x then end", "error")
    end)
  end)
end)

describe("the module's file list", function()
  it("has the main file, the panel submodules and the focus submodule", function()
    assert.are.same(
      { "rex/rex_bridge.lua", "rex/rex_bridge/focus.lua", "rex/rex_bridge/panel.lua", "rex/rex_bridge/panel_rules.lua" },
      MODULE_FILES
    )
  end)
end)

for _, path in ipairs(MODULE_FILES) do
  describe(path .. " source", function()
    local code = src.strip(read(path))

    for _, needle in ipairs(BANNED) do
      it(("has no %q in its code"):format(needle), function()
        local hits = lines_with(code, needle)
        assert.are.same({}, hits, ("%q found on line(s) %s"):format(needle, table.concat(hits, ", ")))
      end)
    end

    for _, rule in ipairs(BAN_RULES) do
      it(("has no %s in its code (pattern %s)"):format(rule.name, rule.pattern), function()
        local hits, allowed_count = ban_hits_after_allowlist(path, code, rule)
        local where = {}
        for _, hit in ipairs(hits) do
          table.insert(where, ("%d: %s"):format(hit.line, hit.text))
        end
        assert.are.same({}, where, rule.name .. " found")
        local allowed = (BAN_ALLOWED[path] or {})[rule.name]
        if allowed ~= nil then
          assert.are.equal(1, allowed_count, "the allowlisted line should appear exactly once: " .. allowed)
        end
      end)
    end

    it("keeps the banned words out of its comments too", function()
      local raw = read(path)
      for _, needle in ipairs(BANNED) do
        assert.are.same({}, lines_with(raw, needle), needle .. " appears in a comment")
      end
    end)

    it("is valid Lua 5.1 syntax (as far as LuaJIT can tell)", function()
      local chunk, err = loadstring(read(path), "=" .. path)
      assert.is_not_nil(chunk, err)
    end)

    it("runs commands through absolute paths only", function()
      for argv0 in code:gmatch("exec[_ok]*%(%s*{%s*([^,}]+)") do
        assert.matches("^[A-Z_]+$", argv0, "exec argv[1] should be a path constant: " .. argv0)
      end
      for path_value in code:gmatch('local [A-Z_]+ = "([^"]+)"') do
        if path_value:find("/", 1, true) then
          assert.matches("^/", path_value)
        end
      end
    end)

    it("has no print(", function()
      assert.are.same({}, lines_with(code, "print("))
    end)
  end)
end

describe("ban rules", function()
  it("catch the known ways around the plain strings", function()
    local bypasses = {
      ["the name pcall"] = { "local ok = pcall (f)", "local p = pcall; p(f)", "_G.pcall(f)" },
      ["the name xpcall"] = { "xpcall (f, g)", "local x = xpcall" },
      ["a field named invoke"] = { "rex.invoke('a')", "rex . invoke('a')", "local r = rex; r.invoke()" },
      ["a field named sleep"] = { "rex.sleep(1)", "rex .sleep(1)", "r:sleep(1)" },
      ["a bracket lookup of invoke"] = { 'rex["invoke"]("a")', "rex [ 'invoke' ]('a')" },
      ["a bracket lookup of sleep"] = { 'rex["sleep"](1)', "rex[ 'sleep' ](1)" },
      ["a bracket lookup of pcall"] = { '_G["pcall"](f)', "_G['xpcall'](f, g)" },
    }
    for _, rule in ipairs(BAN_RULES) do
      local samples = bypasses[rule.name]
      assert.is_not_nil(samples, "no bypass samples for " .. rule.name)
      for _, sample in ipairs(samples) do
        assert.are.equal(1, #ban_hits(sample, rule), ("%s should catch: %s"):format(rule.name, sample))
      end
    end
  end)

  it("leave look-alike names and strings alone", function()
    local clean = table.concat({
      'local SLEEP = "/bin/sleep"',
      "local my_pcall_helper = 1",
      "local pcalls = 2",
      'error("do not wrap waits in pcall or call rex.sleep")',
      "local t = { sleeper = 1 }; t.sleeper = 2",
      "M.invoked = true",
    }, "\n")
    for _, rule in ipairs(BAN_RULES) do
      assert.are.same({}, ban_hits(clean, rule), rule.name)
    end
  end)
end)

describe("rex/snippet.lua source", function()
  local raw = read(SNIPPET_PATH)
  local lines = vim.split(raw, "\n", { plain = true, trimempty = true })

  it("starts and ends with the marker lines", function()
    assert.are.equal("-- >>> rex-nvim-bridge v0.1.0 (https://github.com/Vractos/rex-nvim-bridge)", lines[1])
    assert.are.equal("-- <<< rex-nvim-bridge", lines[#lines])
  end)

  it("names the version of the module in its marker line", function()
    local version = read(MODULE_PATH):match('\nM%.VERSION = "([^"]+)"')
    assert.is_not_nil(version)
    assert.is_not_nil(lines[1]:find(" v" .. version .. " ", 1, true))
  end)

  it("has one marked repo path, read from REX_NVIM_BRIDGE_DIR or lazy.nvim's dir", function()
    local repo_lines = {}
    for _, line in ipairs(lines) do
      if line:match("^%s*local repo = ") then
        table.insert(repo_lines, line)
      end
    end
    assert.are.equal(1, #repo_lines)
    assert.is_not_nil(repo_lines[1]:find('os.getenv("REX_NVIM_BRIDGE_DIR")', 1, true))
    assert.is_not_nil(repo_lines[1]:find('"/.local/share/nvim/lazy/rex-nvim-bridge"', 1, true))
    assert.matches("%-%- EDIT ME", repo_lines[1])
  end)

  it("has no personal paths and no design-document references", function()
    assert.is_nil(raw:find("Developer/Personal", 1, true))
    assert.is_nil(raw:find("DESIGN", 1, true))
  end)

  it("has no error( call outside a function", function()
    assert.are.same({}, src.calls_outside_functions(raw, "error"))
  end)

  it("keeps its code in one do ... end block", function()
    local code = vim.trim(src.strip(raw))
    assert.matches("^do%s", code)
    assert.matches("%send$", code)
  end)

  it("calls setup() with no options", function()
    local code = src.strip(raw)
    assert.is_not_nil(code:find('require("rex_bridge").setup()', 1, true))
  end)
end)

---A stub of the parts of the Rex Lua API the module and the snippet use.
---@class RexStub
---@field actions table<string, table>
---@field binds { key: string, action: any, args: table|nil }[]
---@field settings table<string, any>
---@field execs string[][]
---@field exec_override? fun(argv: string[], opts: table): (table|nil, string|nil)
---@field json table

---@return RexStub
local function make_rex_stub()
  local stub = { actions = {}, binds = {}, settings = {}, execs = {} }
  function stub.action(def)
    stub.actions[def.name] = def
  end
  function stub.bind(key, action, args)
    table.insert(stub.binds, { key = key, action = action, args = args })
  end
  function stub.set(key, value)
    stub.settings[key] = value
  end
  function stub.exec(argv, opts)
    table.insert(stub.execs, argv)
    if stub.exec_override ~= nil then
      local r, err = stub.exec_override(argv, opts)
      if r ~= nil or err ~= nil then
        return r, err
      end
    end
    if argv[1] == "/bin/mkdir" then
      vim.fn.mkdir(argv[#argv], "p")
      return { code = 0, ok = true, stdout = "", stderr = "" }
    end
    if argv[1] == "/usr/bin/git" and argv[2] == "-C" then
      -- Fake work tree: everything under /work/repo is in it.
      if argv[3]:find("^/work/repo") then
        return { code = 0, ok = true, stdout = "/work/repo\n", stderr = "" }
      end
      return { code = 128, ok = false, stdout = "", stderr = "fatal: not a git repository" }
    end
    if argv[1] == "/usr/bin/git" then
      return { code = 0, ok = true, stdout = "git version 9.9.9\n", stderr = "" }
    end
    return { code = 0, ok = true, stdout = "", stderr = "" }
  end
  stub.json = {
    encode = function(value)
      return vim.json.encode(value)
    end,
    -- Like rex.json.decode on rev 31: nil plus a message for bad JSON (scratch server).
    decode = function(text)
      local ok, value = pcall(vim.json.decode, text, { luanil = { object = true, array = true } })
      if not ok then
        return nil, "rex.json.decode: text is not valid JSON"
      end
      return value
    end,
  }
  return stub
end

---@class FakeSessionCall
---@field method string
---@field args table

---A small in-memory model of one session for bridge_panel: one window with a tiled
---layer holding a Neovim block. It answers rex.session.* and rex.block.call the way
---the scratch server did (errors come back as nil, message).
---@param stub RexStub
---@return table fake
local function install_fake_session(stub)
  local fake = { calls = {}, processes = {}, fail = {}, next_id = 0 }
  fake.view = {
    revision = 1,
    session_id = "session:1",
    active_window_id = "window:1",
    windows = {
      {
        window_id = "window:1",
        focused_block_id = "block:nvim",
        layers = {
          {
            layer_id = "layer:tiled",
            kind = "tiled",
            bounds = { 0, 0, 1, 1 },
            blocks = { { block_id = "block:nvim", label = "nvim" } },
          },
        },
      },
    },
  }
  fake.processes["block:nvim"] = { foreground = { name = "nvim", argv0 = "nvim", cwd = "/work/repo/src" } }

  local function window()
    return fake.view.windows[1]
  end

  ---@param layer_id string
  ---@return table|nil layer
  ---@return integer|nil index
  function fake.layer(layer_id)
    for i, layer in ipairs(window().layers) do
      if layer.layer_id == layer_id then
        return layer, i
      end
    end
    return nil, nil
  end

  ---A visible layer with blocks other than the given one?
  local function other_visible(layer_id)
    for _, layer in ipairs(window().layers) do
      if layer.layer_id ~= layer_id and layer.state ~= "minimized" and #layer.blocks > 0 then
        return layer
      end
    end
    return nil
  end

  local function record(method, args)
    table.insert(fake.calls, { method = method, args = vim.deepcopy(args) })
    return fake.fail[method]
  end

  ---Add a floating layer with one labelled block (as if made by someone else).
  ---opts.others: labels of more blocks in the same layer (a split float).
  function fake.add_float(label, opts)
    opts = opts or {}
    fake.next_id = fake.next_id + 1
    local layer = {
      layer_id = "layer:" .. fake.next_id,
      kind = opts.kind or "floating",
      bounds = { 0.1, 0.1, 0.5, 0.5 },
      state = opts.state,
      blocks = { { block_id = "block:" .. fake.next_id, label = label } },
    }
    for _, other in ipairs(opts.others or {}) do
      fake.next_id = fake.next_id + 1
      table.insert(layer.blocks, { block_id = "block:" .. fake.next_id, label = other })
    end
    if opts.kind == "tiled" then
      table.insert(window().layers[1].blocks, layer.blocks[1])
      layer = window().layers[1]
      return layer, layer.blocks[#layer.blocks].block_id
    end
    table.insert(window().layers, layer)
    return layer, layer.blocks[1].block_id
  end

  ---Methods that change something: the names of the calls made so far.
  function fake.changes()
    local names = {}
    for _, c in ipairs(fake.calls) do
      if c.method ~= "view" and c.method ~= "process" then
        table.insert(names, c.method)
      end
    end
    return names
  end

  stub.session = {}
  function stub.session.view(args)
    local err = record("view", args)
    if err then
      return nil, err
    end
    return vim.deepcopy(fake.view)
  end
  function stub.session.new_layer(args)
    local err = record("new_layer", args)
    if err then
      return nil, err
    end
    fake.next_id = fake.next_id + 1
    local block_id = "block:" .. fake.next_id
    table.insert(window().layers, {
      layer_id = "layer:" .. fake.next_id,
      kind = "floating",
      bounds = args.bounds,
      blocks = { { block_id = block_id, label = args.layout.block.label } },
    })
    if args.focus then
      window().focused_block_id = block_id
    end
    return { layer_id = "layer:" .. fake.next_id, block_ids = { block_id }, revision = 2 }
  end
  function stub.session.set_layer_state(args)
    local err = record("set_layer_state", args)
    if err then
      return nil, err
    end
    local layer = fake.layer(args.layer_id)
    if layer == nil then
      return nil, "layer not found"
    end
    if args.state == "minimized" then
      local behind = other_visible(args.layer_id)
      if behind == nil then
        return nil, ("cannot minimize layer %s: it has the window's last visible panes"):format(args.layer_id)
      end
      layer.state = "minimized"
      if window().focused_block_id == layer.blocks[1].block_id then
        window().focused_block_id = behind.blocks[1].block_id
      end
      return { revision = 3 }
    end
    layer.state = nil
    if args.focus then
      window().focused_block_id = layer.blocks[1].block_id
    end
    return { revision = 3 }
  end
  function stub.session.resize_layer(args)
    local err = record("resize_layer", args)
    if err then
      return nil, err
    end
    local layer = fake.layer(args.layer_id)
    layer.bounds = args.bounds
    return { revision = 4 }
  end
  function stub.session.focus_block(args)
    local err = record("focus_block", args)
    if err then
      return nil, err
    end
    window().focused_block_id = args.block_id
    return { revision = 5 }
  end
  function stub.session.close_layer(args)
    local err = record("close_layer", args)
    if err then
      return nil, err
    end
    local _, index = fake.layer(args.layer_id)
    table.remove(window().layers, index)
    return { revision = 6 }
  end
  stub.block = {
    call = function(creator, method, args)
      local err = record(method, args)
      if err then
        return nil, err
      end
      assert(creator == "com.superlogical.terminal", "unexpected creator " .. tostring(creator))
      local process = fake.processes[args.block_id]
      if process == nil then
        return nil, "no process for " .. tostring(args.block_id)
      end
      return vim.deepcopy(process)
    end,
  }
  return fake
end

describe("rex/snippet.lua against a stub rex", function()
  local saved_rex, saved_path, saved_loaded, saved_dir, saved_home

  before_each(function()
    saved_rex = _G.rex
    saved_path = package.path
    saved_loaded = package.loaded["rex_bridge"]
    saved_dir = vim.env.REX_NVIM_BRIDGE_DIR
    saved_home = vim.env.HOME
    -- The snippet finds the module through this variable (or the default dir).
    vim.env.REX_NVIM_BRIDGE_DIR = vim.fn.getcwd()
  end)

  after_each(function()
    _G.rex = saved_rex
    package.path = saved_path
    package.loaded["rex_bridge"] = saved_loaded
    package.preload["rex_bridge"] = nil
    vim.env.REX_NVIM_BRIDGE_DIR = saved_dir
    vim.env.HOME = saved_home
  end)

  ---Run the snippet; it must never raise.
  local function run_snippet()
    local chunk = assert(loadstring(read(SNIPPET_PATH), "=snippet.lua"))
    local ok, err = pcall(chunk)
    assert.is_true(ok, tostring(err))
  end

  ---The fallback bridge_status's error message.
  ---@param stub RexStub
  ---@return string
  local function fallback_error(stub)
    local status = stub.actions.bridge_status
    assert.is_not_nil(status, "no fallback bridge_status")
    assert.are.equal("Bridge: status", status.title)
    local run_ok, run_err = pcall(status.run, {}, {})
    assert.is_false(run_ok)
    return run_err
  end

  it("defines the fallback bridge_status when the module fails to load", function()
    local stub = make_rex_stub()
    _G.rex = stub
    package.loaded["rex_bridge"] = nil
    package.preload["rex_bridge"] = function()
      error("syntax error near 'broken'")
    end
    run_snippet()
    assert.matches("syntax error near 'broken'", stub.settings["rex_bridge.load_error"])
    assert.matches("^rex_bridge failed to load: .*syntax error near 'broken'", fallback_error(stub))
  end)

  it("calls setup() once, with no options, when the module loads", function()
    local stub = make_rex_stub()
    _G.rex = stub
    local calls = {}
    package.loaded["rex_bridge"] = nil
    package.preload["rex_bridge"] = function()
      return {
        setup = function(...)
          table.insert(calls, select("#", ...))
        end,
      }
    end
    run_snippet()
    assert.are.same({ 0 }, calls)
    assert.is_nil(stub.actions.bridge_status)
    assert.are.equal(1, (package.path:find(vim.fn.getcwd() .. "/rex/?.lua;", 1, true)))
  end)

  it("reports a repo dir without the module, and does not touch package.path", function()
    local stub = make_rex_stub()
    _G.rex = stub
    local missing = h.scratch_dir("snippet-missing") .. "/nowhere"
    vim.env.REX_NVIM_BRIDGE_DIR = missing
    local before = package.path
    run_snippet()
    local want = "rex-nvim-bridge not found at " .. missing .. " — set the path in this block"
    assert.are.equal(want, stub.settings["rex_bridge.load_error"])
    assert.are.equal("rex_bridge failed to load: " .. want, fallback_error(stub))
    assert.are.equal(before, package.path)
  end)

  it("looks in lazy.nvim's dir under HOME when REX_NVIM_BRIDGE_DIR is unset", function()
    local stub = make_rex_stub()
    _G.rex = stub
    local home = h.scratch_dir("snippet-home")
    vim.env.HOME = home
    vim.env.REX_NVIM_BRIDGE_DIR = nil
    run_snippet()
    assert.matches(
      "^rex%-nvim%-bridge not found at " .. vim.pesc(home .. "/.local/share/nvim/lazy/rex-nvim-bridge") .. " ",
      stub.settings["rex_bridge.load_error"]
    )
  end)

  it("loads the module from the lazy.nvim dir under HOME", function()
    local stub = make_rex_stub()
    _G.rex = stub
    local home = h.scratch_dir("snippet-lazy")
    local lazy_dir = home .. "/.local/share/nvim/lazy"
    vim.fn.mkdir(lazy_dir, "p")
    assert(vim.uv.fs_symlink(vim.fn.getcwd(), lazy_dir .. "/rex-nvim-bridge"))
    vim.env.HOME = home
    vim.env.REX_NVIM_BRIDGE_DIR = nil
    local calls = 0
    package.loaded["rex_bridge"] = nil
    package.preload["rex_bridge"] = function()
      return {
        setup = function()
          calls = calls + 1
        end,
      }
    end
    run_snippet()
    assert.are.equal(1, calls)
    assert.is_nil(stub.settings["rex_bridge.load_error"])
    assert.are.equal(1, (package.path:find(lazy_dir .. "/rex-nvim-bridge/rex/?.lua;", 1, true)))
  end)

  it("lets no error escape when rex.set and rex.action raise in the fallback", function()
    local stub = make_rex_stub()
    stub.set = function()
      error("rex.set: unknown key")
    end
    stub.action = function()
      error("rex.action: bad definition")
    end
    _G.rex = stub
    vim.env.REX_NVIM_BRIDGE_DIR = h.scratch_dir("snippet-raise") .. "/nowhere"
    run_snippet()
  end)
end)

---Put rex/?.lua first on package.path (as the snippet does) and forget the cached
---submodules, so each test gets fresh copies. Returns a restore function.
---@return fun()
local function use_module_path()
  local saved_path = package.path
  package.path = vim.fn.getcwd() .. "/rex/?.lua;" .. package.path
  package.loaded["rex_bridge.panel"] = nil
  package.loaded["rex_bridge.panel_rules"] = nil
  package.loaded["rex_bridge.focus"] = nil
  return function()
    package.path = saved_path
    package.loaded["rex_bridge.panel"] = nil
    package.loaded["rex_bridge.panel_rules"] = nil
    package.loaded["rex_bridge.focus"] = nil
  end
end

---@return table module  a fresh copy of the module (module state reset, as on reload),
---                      loaded by absolute path like the server does
local function load_module()
  return dofile(vim.fn.getcwd() .. "/" .. MODULE_PATH)
end

describe("rex/rex_bridge.lua logic against a stub rex", function()
  local saved_rex, saved_state, stub, dir, restore_path

  before_each(function()
    saved_rex = _G.rex
    saved_state = vim.env.REX_BRIDGE_STATE
    stub = make_rex_stub()
    _G.rex = stub
    dir = h.scratch_dir("rex-module") .. "/state"
    vim.env.REX_BRIDGE_STATE = dir
    restore_path = use_module_path()
  end)

  after_each(function()
    _G.rex = saved_rex
    vim.env.REX_BRIDGE_STATE = saved_state
    restore_path()
  end)

  describe("setup()", function()
    it("defines only bridge_status, bridge_panel and bridge_focus, and binds no key, by default", function()
      local m = load_module()
      m.setup()
      local names = vim.tbl_keys(stub.actions)
      table.sort(names)
      assert.are.same({ "bridge_focus", "bridge_panel", "bridge_status" }, names)
      assert.are.equal("Bridge: focus a block", stub.actions.bridge_focus.title)
      assert.are.same({ block = "string" }, stub.actions.bridge_focus.args)
      assert.are.equal("Bridge: panel", stub.actions.bridge_panel.title)
      assert.are.same({ name = "string", op = "string", cwd = "string?" }, stub.actions.bridge_panel.args)
      for _, def in pairs(stub.actions) do
        assert.is_string(def.title)
        assert.is_table(def.args)
      end
      assert.are.same({}, stub.binds)
      assert.are.same({}, stub.execs, "setup() must not run commands at load time")
      assert.are.equal(dir, m.state_dir())
    end)

    it("has no test-only wording in the palette titles and descriptions", function()
      load_module().setup()
      for name, def in pairs(stub.actions) do
        for _, text in ipairs({ def.title, def.description }) do
          assert.is_nil(text:find("trial", 1, true), name)
          assert.is_nil(text:find("DESIGN", 1, true), name)
          assert.is_nil(text:match("%f[%w]M%d%f[^%w]"), name)
        end
      end
    end)

    it("bridge_status reports ok, version 0.1.0 and protocol 1", function()
      local m = load_module()
      m.setup()
      assert.are.equal("0.1.0", m.VERSION)
      assert.are.equal(1, m.PROTOCOL)
      assert.are.same({ ok = true, version = "0.1.0", protocol = 1 }, stub.actions.bridge_status.run({}, {}))
    end)

    it("binds the four keys as action binds when key_probe is on (with test_actions)", function()
      load_module().setup({ test_actions = true, key_probe = true })
      assert.are.same({ key = "string" }, stub.actions.bridge_key_probe.args)
      assert.are.same({
        { key = "cmd+l", action = "bridge_key_probe", args = { key = "cmd+l" } },
        { key = "cmd+u", action = "bridge_key_probe", args = { key = "cmd+u" } },
        { key = "cmd+i", action = "bridge_key_probe", args = { key = "cmd+i" } },
        { key = "shift+cmd+l", action = "bridge_key_probe", args = { key = "shift+cmd+l" } },
      }, stub.binds)
    end)

    it("refuses key_probe without test_actions, and defines nothing", function()
      assert.has_error(function()
        load_module().setup({ key_probe = true })
      end, "rex_bridge.setup: key_probe needs test_actions = true")
      assert.are.same({}, stub.actions)
      assert.are.same({}, stub.binds)
    end)

    it("defines bridge_probe, bridge_lock_test and the test-only bridge_panel args only with test_actions", function()
      load_module().setup({ test_actions = true })
      local names = vim.tbl_keys(stub.actions)
      table.sort(names)
      assert.are.same({ "bridge_focus", "bridge_lock_test", "bridge_panel", "bridge_probe", "bridge_status" }, names)
      assert.are.same({}, stub.actions.bridge_probe.args)
      assert.are.same({ seconds = "number?" }, stub.actions.bridge_lock_test.args)
      assert.is_nil(stub.actions.bridge_key_probe)
      assert.are.same(
        { name = "string", op = "string", cwd = "string?", bin_dir = "string?", test_delay = "number?" },
        stub.actions.bridge_panel.args
      )
      assert.are.same({}, stub.binds)
    end)

    it("binds the four panel keys as action binds to bridge_panel when keys is on", function()
      load_module().setup({ keys = true })
      assert.are.same({
        { key = "cmd+l", action = "bridge_panel", args = { name = "lazygit", op = "toggle" } },
        { key = "shift+cmd+l", action = "bridge_panel", args = { name = "lazygit", op = "flip" } },
        { key = "cmd+u", action = "bridge_panel", args = { name = "shell", op = "toggle" } },
        { key = "cmd+i", action = "bridge_panel", args = { name = "claude", op = "toggle" } },
      }, stub.binds)
      assert.is_nil(stub.actions.bridge_key_probe)
      assert.is_nil(stub.actions.bridge_lock_test)
      assert.are.same({}, stub.execs, "setup() must not run commands at load time")
    end)

    it("raises when keys and key_probe are both on, and defines nothing", function()
      local m = load_module()
      assert.has_error(function()
        m.setup({ keys = true, key_probe = true })
      end, "rex_bridge.setup: keys and key_probe cannot both be on (they bind the same keys)")
      assert.are.same({}, stub.actions)
      assert.are.same({}, stub.binds)
    end)

    it("binds nothing with keys = false", function()
      load_module().setup({ keys = false })
      assert.are.same({}, stub.binds)
    end)

    it("finds the repo from its own path", function()
      assert.are.same({ vim.fn.getcwd(), nil }, { load_module().repo_dir() })
    end)

    it("returns nil and an error when its own path cannot be read", function()
      local m = load_module()
      local real_getinfo = debug.getinfo
      -- selene: allow(incorrect_standard_library_use)
      debug.getinfo = function() ---@diagnostic disable-line: duplicate-set-field
        return { source = "=[string]" }
      end
      local ok, got_dir, err = pcall(m.repo_dir)
      -- selene: allow(incorrect_standard_library_use)
      debug.getinfo = real_getinfo
      assert.is_true(ok, tostring(got_dir))
      assert.is_nil(got_dir)
      assert.matches('cannot find the rex%-nvim%-bridge directory: this file\'s source is "=%[string%]"', err)
    end)

    it("raises on unknown or mistyped options", function()
      local m = load_module()
      assert.has_error(function()
        m.setup({ bogus = 1, key_probe = "yes" })
      end, 'rex_bridge.setup: option key_probe: expected a boolean, got string; unknown option "bogus"')
      assert.has_error(function()
        m.setup("x")
      end, "rex_bridge.setup: opts must be a table, got string")
      assert.are.same({}, stub.actions)
    end)

    it("does nothing on a second call in one load", function()
      local m = load_module()
      m.setup()
      assert.are.equal(3, vim.tbl_count(stub.actions))
      stub.actions = {}
      assert.has_no_error(function()
        m.setup({ keys = true, test_actions = true })
      end)
      assert.are.same({}, stub.actions, "the second call defines nothing")
      assert.are.same({}, stub.binds, "the second call binds nothing")
    end)

    it("defines nothing when a submodule fails to load", function()
      for _, sub in ipairs({ "rex_bridge.panel", "rex_bridge.focus" }) do
        stub.actions = {}
        -- LuaJIT leaves a marker in package.loaded after a failed require.
        package.loaded["rex_bridge.panel"] = nil
        package.loaded["rex_bridge.focus"] = nil
        package.preload[sub] = function()
          error("broken " .. sub)
        end
        local m = load_module()
        local ok, err = pcall(m.setup, { keys = true })
        package.preload[sub] = nil
        package.loaded[sub] = nil
        assert.is_false(ok)
        assert.matches("broken " .. vim.pesc(sub), err)
        assert.are.same({}, stub.actions, sub)
        assert.are.same({}, stub.binds, sub)
        assert.is_nil(m.state_dir(), sub)
      end
    end)

    it("can run setup() again after a failed first call", function()
      local m = load_module()
      assert.has_error(function()
        m.setup({ bogus = true })
      end)
      m.setup()
      assert.is_not_nil(stub.actions.bridge_status)
    end)

    it("falls back to $HOME/.local/state/rex-nvim-bridge", function()
      vim.env.REX_BRIDGE_STATE = nil
      local m = load_module()
      assert.are.equal(vim.env.HOME .. "/.local/state/rex-nvim-bridge", (m.resolve_state_dir()))
    end)
  end)

  describe("inflight lock", function()
    it("gives busy while an entry is young, and frees it on finish", function()
      local m = load_module()
      assert.is_true(m.begin("w1lazygit"))
      local ok, reason = m.begin("w1lazygit")
      assert.is_false(ok)
      assert.are.equal("busy", reason)
      assert.is_true(m.begin("w1claude"), "keys are independent")
      local result = { action = "created" }
      assert.are.equal(result, m.finish("w1lazygit", result))
      assert.is_true(m.begin("w1lazygit"))
    end)

    describe("with a stubbed clock", function()
      local real_time, clock

      before_each(function()
        real_time = os.time
        clock = 1000000
        -- The module reads os.time() on every begin(); replace it with a clock we move.
        -- selene: allow(incorrect_standard_library_use)
        os.time = function() ---@diagnostic disable-line: duplicate-set-field
          return clock
        end
      end)

      after_each(function()
        -- selene: allow(incorrect_standard_library_use)
        os.time = real_time
      end)

      it("keeps the default age limit at 10 s", function()
        assert.are.equal(10, load_module().LOCK_MAX_AGE_S)
      end)

      it("stays busy up to 10 whole seconds and frees the key after that", function()
        local m = load_module()
        assert.is_true(m.begin("k"))
        clock = clock + 9
        assert.are.same({ false, "busy" }, { m.begin("k") })
        -- os.time() has 1 s steps: a whole-second difference of 10 can be a real age
        -- of just over 9 s, so 10 is still busy (rex_bridge.lua begin()).
        clock = clock + 1
        assert.are.same({ false, "busy" }, { m.begin("k") })
        clock = clock + 1
        assert.are.same({ true }, { m.begin("k") })
        -- The new entry starts its own 10 s.
        clock = clock + 10
        assert.are.same({ false, "busy" }, { m.begin("k") })
      end)

      it("frees a key at once on finish(), whatever the clock says", function()
        local m = load_module()
        assert.is_true(m.begin("k"))
        m.finish("k", nil)
        assert.is_true(m.begin("k"))
      end)
    end)

    it("rejects a key that is not a string", function()
      local m = load_module()
      assert.has_error(function()
        m.begin(nil)
      end)
    end)
  end)

  describe("log writer", function()
    it("appends one UTC line per entry", function()
      local m = load_module()
      m.setup()
      local path = assert(m.log("info", "first\nline"))
      assert(m.log("error", "second"))
      local text = read(path)
      local lines = vim.split(text, "\n", { trimempty = true })
      assert.are.equal(2, #lines)
      assert.matches("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ INFO first line$", lines[1])
      assert.matches("^%S+ ERROR second$", lines[2])
    end)

    it("creates the STATE dir owner-only (mkdir -p -m 700)", function()
      local m = load_module()
      m.setup()
      assert(m.log("info", "x"))
      local mkdirs = {}
      for _, argv in ipairs(stub.execs) do
        if argv[1] == "/bin/mkdir" then
          table.insert(mkdirs, argv)
        end
      end
      assert.are.equal(1, #mkdirs)
      assert.are.same({ "/bin/mkdir", "-p", "-m", "700" }, { unpack(mkdirs[1], 1, 4) })
    end)

    it("returns the mkdir failure", function()
      local m = load_module()
      m.setup()
      stub.exec_override = function(argv)
        if argv[1] == "/bin/mkdir" then
          return { code = 1, ok = false, stdout = "", stderr = "mkdir: Permission denied" }
        end
      end
      local path, err = m.log("info", "x")
      assert.is_nil(path)
      assert.matches("cannot create STATE dir: /bin/mkdir failed %(code 1.*Permission denied", err)
    end)

    it("returns the open failure and retries mkdir next time", function()
      local m = load_module()
      m.setup()
      stub.exec_override = function(argv)
        if argv[1] == "/bin/mkdir" then
          return { code = 0, ok = true, stdout = "", stderr = "" } -- pretend; the dir is missing
        end
      end
      local path, err = m.log("info", "x")
      assert.is_nil(path)
      assert.matches("^open .*/rex%.log: ", err)
      stub.exec_override = nil
      assert.is_string((m.log("info", "y")))
    end)

    it("reports a missing setup()", function()
      local path, err = load_module().log("info", "x")
      assert.is_nil(path)
      assert.matches("setup%(%) has not run", err)
    end)
  end)

  describe("bridge_probe", function()
    it("counts runs and reports each step", function()
      local m = load_module()
      m.setup({ test_actions = true })
      local ctx = { block_id = "block:1", origin = "api" }
      local first = stub.actions.bridge_probe.run(ctx, {})
      local second = stub.actions.bridge_probe.run(ctx, {})
      assert.are.equal(1, first.run_count)
      assert.are.equal(2, second.run_count)
      assert.is_true(second.ok)
      assert.are.equal("nil", second.rex_sleep_type)
      assert.are.equal("git version 9.9.9", second.steps.git.output)
      assert.are.equal(dir .. "/probe.json", second.steps.probe_file.path)
      assert.are.equal(2, vim.json.decode(read(dir .. "/probe.json")).run)
      assert.is_nil((vim.uv.fs_stat(dir .. "/probe.json.tmp")))
      assert.matches("INFO probe run=2 block_id=block:1 origin=api", read(dir .. "/rex.log"))
    end)

    it("keeps the other steps when git fails", function()
      local m = load_module()
      m.setup({ test_actions = true })
      stub.exec_override = function(argv)
        if argv[1] == "/usr/bin/git" then
          return nil, "/usr/bin/git: no such file"
        end
      end
      local result = stub.actions.bridge_probe.run({}, {})
      assert.is_false(result.ok)
      assert.is_false(result.steps.git.ok)
      assert.matches("did not run: /usr/bin/git: no such file", result.steps.git.error)
      assert.is_true(result.steps.probe_file.ok)
      assert.is_true(result.steps.log.ok)
    end)
  end)

  describe("bridge_key_probe and bridge_lock_test", function()
    it("logs the key and ctx", function()
      local m = load_module()
      m.setup({ test_actions = true, key_probe = true })
      local result = stub.actions.bridge_key_probe.run({ block_id = "block:2", origin = "key" }, { key = "cmd+u" })
      assert.are.equal("cmd+u", result.key)
      assert.matches("key_probe key=cmd%+u block_id=block:2 origin=key", read(dir .. "/rex.log"))
      assert.has_error(function()
        stub.actions.bridge_key_probe.run({}, {})
      end, "bridge_key_probe: key is required (a string)")
    end)

    it("reports created and frees the lock, also after a failed sleep", function()
      local m = load_module()
      m.setup({ test_actions = true })
      local run = stub.actions.bridge_lock_test.run
      assert.are.same({ action = "created" }, run({}, { seconds = 0.1 }))
      assert.are.same({ "/bin/sleep", "0.1" }, stub.execs[#stub.execs])
      stub.exec_override = function(argv)
        if argv[1] == "/bin/sleep" then
          return { code = -1, ok = false, signal = "SIGTERM", timed_out = true, stdout = "", stderr = "" }
        end
      end
      assert.has_error(function()
        run({}, { seconds = 0.1 })
      end)
      assert.is_true(m.begin("test"), "the error path must clear the lock")
      assert.has_error(function()
        run({}, { seconds = 99 })
      end)
    end)
  end)
end)

describe("rex_bridge/panel_rules.lua", function()
  local rules, restore_path

  before_each(function()
    restore_path = use_module_path()
    rules = require("rex_bridge.panel_rules")
  end)

  after_each(function()
    restore_path()
  end)

  it("implements the toggle/show/hide/ensure table plus flip", function()
    -- Rows: missing, minimized, visible+focused, visible+not focused, docked, docked+focused.
    local want = {
      toggle = { "create", "show", "minimize", "raise", "focus_block", "nothing" },
      show = { "create", "show", "raise", "raise", "focus_block", "focus_block" },
      hide = { "nothing", "nothing", "minimize", "minimize", "nothing", "nothing" },
      ensure = { "create_quiet", "report", "report", "report", "report", "report" },
      flip = { "create", "resize_show", "resize", "resize", "nothing", "nothing" },
    }
    local states = { "missing", "minimized", "focused", "visible", "docked", "docked_focused" }
    for op, steps in pairs(want) do
      for i, state in ipairs(states) do
        assert.are.equal(steps[i], rules.decide(op, state), op .. " / " .. state)
      end
    end
  end)

  it("names the label, bounds and env of each panel", function()
    assert.are.equal("lazygit", rules.PANELS.lazygit.label)
    assert.are.equal("claude", rules.PANELS.claude.label)
    assert.are.equal("shell drawer", rules.PANELS.shell.label)
    assert.are.same({ 0.075, 0.06, 0.85, 0.88 }, rules.bounds("lazygit", "float"))
    assert.are.same({ 0.55, 0, 0.45, 1 }, rules.bounds("lazygit", "side"))
    assert.are.same({ 0.52, 0.05, 0.45, 0.88 }, rules.bounds("claude", nil))
    assert.are.same({ 0, 0.6, 1, 0.4 }, rules.bounds("shell", nil))
    assert.are.same({ REX_BRIDGE_PANEL = "claude", DISABLE_AUTO_UPDATE = "true" }, rules.PANELS.claude.env)
    assert.are.same({ REX_BRIDGE_PANEL = "lazygit" }, rules.PANELS.lazygit.env)
    assert.are.same({ REX_BRIDGE_PANEL = "shell" }, rules.PANELS.shell.env)
  end)

  it("reads the mode from the state table, default float", function()
    assert.are.same({ "float" }, { rules.mode_from_state(nil) })
    assert.are.same({ "side" }, { rules.mode_from_state({ lazygit_mode = "side" }) })
    assert.are.same({ "float" }, { rules.mode_from_state({}) })
    local mode, problem = rules.mode_from_state({ lazygit_mode = "diagonal" })
    assert.are.equal("float", mode)
    assert.matches("unknown lazygit_mode diagonal", problem)
    assert.are.equal("side", rules.other_mode("float"))
    assert.are.equal("float", rules.other_mode("side"))
  end)

  it("labels a process by script, argv0 and name, without a login dash", function()
    assert.are.same({ "zsh", "zsh" }, rules.process_names({ argv0 = "-zsh", name = "zsh" }))
    assert.are.same(
      { "lazygit", "perl", "perl" },
      rules.process_names({ script = "/x/bin/lazygit", argv0 = "/usr/bin/perl", name = "perl" })
    )
    assert.are.equal("claude", rules.process_label({ argv0 = "claude", name = "2.1.337" }))
    assert.are.same({}, rules.process_names(nil))
  end)

  it("sees Lazygit as the foreground or as an ancestor", function()
    assert.is_true(rules.runs({ foreground = { name = "lazygit" } }, "lazygit"))
    assert.is_true(
      rules.runs(
        { foreground = { name = "nvim" }, ancestors = { { name = "lazygit" }, { argv0 = "-zsh", name = "zsh" } } },
        "lazygit"
      )
    )
    assert.is_false(rules.runs({ foreground = { argv0 = "-zsh", name = "zsh" } }, "lazygit"))
  end)

  it("calls a terminal a plain shell only when no other program sits between", function()
    assert.is_true(rules.is_plain_shell({ foreground = { argv0 = "-zsh", name = "zsh" } }))
    assert.is_true(
      rules.is_plain_shell({ foreground = { name = "bash" }, ancestors = { { name = "zsh" }, { name = "login" } } })
    )
    assert.is_false(
      rules.is_plain_shell({ foreground = { name = "bash" }, ancestors = { { argv0 = "claude", name = "2.1.337" } } })
    )
    assert.is_false(rules.is_plain_shell({ foreground = { argv0 = "claude", name = "2.1.337" } }))
  end)

  it("checks leftovers only when a floating panel is reused", function()
    local float = { layer_id = "l", block_id = "b", kind = "floating" }
    local docked = { layer_id = "t", block_id = "b", kind = "tiled" }
    assert.is_true(rules.needs_leftover_check("lazygit", "toggle", "show", float))
    assert.is_true(rules.needs_leftover_check("lazygit", "toggle", "raise", float))
    assert.is_true(rules.needs_leftover_check("lazygit", "flip", "resize", float))
    assert.is_false(rules.needs_leftover_check("lazygit", "toggle", "minimize", float))
    assert.is_false(rules.needs_leftover_check("lazygit", "hide", "minimize", float))
    assert.is_false(rules.needs_leftover_check("lazygit", "show", "focus_block", docked))
    assert.is_true(rules.needs_leftover_check("claude", "ensure", "report", float))
    assert.is_false(rules.needs_leftover_check("claude", "toggle", "raise", float))
    assert.is_false(rules.needs_leftover_check("shell", "show", "raise", float))
    assert.is_false(rules.needs_leftover_check("lazygit", "show", "create", nil))
  end)

  it("counts the blocks of the found panel's layer, and closes only a one-block float", function()
    local window = {
      layers = {
        {
          layer_id = "t",
          kind = "tiled",
          blocks = { { block_id = "b1", label = "nvim" }, { block_id = "b2", label = "shell drawer" } },
        },
        {
          layer_id = "f",
          kind = "floating",
          blocks = { { block_id = "b3", label = "my work" }, { block_id = "b4", label = "lazygit" } },
        },
        { layer_id = "g", kind = "floating", blocks = { { block_id = "b5", label = "claude" } } },
      },
    }
    local lazygit = rules.find_panel(window, "lazygit")
    local claude = rules.find_panel(window, "claude")
    local drawer = rules.find_panel(window, "shell drawer")
    assert.are.same({ layer_id = "f", block_id = "b4", kind = "floating", block_count = 2 }, lazygit)
    assert.are.equal(1, claude.block_count)
    assert.is_false(rules.layer_is_panel_only(lazygit), "a split float is never closed")
    assert.is_true(rules.layer_is_panel_only(claude))
    assert.is_false(rules.layer_is_panel_only(drawer), "the tiled layer is never closed")
  end)

  it("treats an unreadable foreground as no leftover, and an ended program as one", function()
    assert.is_false(rules.is_leftover("lazygit", nil))
    assert.is_false(rules.is_leftover("lazygit", { home = "/h" }))
    assert.is_true(rules.has_ended({ last_exit = { exit_code = 1 } }))
    assert.is_false(rules.has_ended({ foreground = { name = "zsh" } }))
  end)

  it("builds the Lazygit config list with or without the user's config files", function()
    assert.are.equal(
      "/u/config.yml,/r/lazygit/bridge.yml",
      rules.lazygit_config_files({ "/u/config.yml" }, "/r/lazygit/bridge.yml")
    )
    assert.are.equal(
      "/a.yml,/b.yml,/r/lazygit/bridge.yml",
      rules.lazygit_config_files({ "/a.yml", "/b.yml" }, "/r/lazygit/bridge.yml")
    )
    assert.are.equal("/r/lazygit/bridge.yml", rules.lazygit_config_files({}, "/r/lazygit/bridge.yml"))
  end)

  describe("the user's Lazygit config", function()
    ---@param env table<string, string>
    ---@return fun(name: string): string|nil
    local function getenv_of(env)
      return function(name)
        return env[name]
      end
    end

    ---@param paths string[]
    ---@return fun(path: string): boolean
    local function exists_of(paths)
      local set = {}
      for _, path in ipairs(paths) do
        set[path] = true
      end
      return function(path)
        return set[path] == true
      end
    end

    local MAC = "/h/Library/Application Support/lazygit/config.yml"
    local DOT_CONFIG = "/h/.config/lazygit/config.yml"
    local XDG = "/x/lazygit/config.yml"

    it("lists the places in Lazygit's order", function()
      assert.are.same(
        { "/c/config.yml", XDG, DOT_CONFIG, MAC },
        rules.lazygit_config_candidates(getenv_of({ HOME = "/h", CONFIG_DIR = "/c", XDG_CONFIG_HOME = "/x" }))
      )
      assert.are.same(
        { DOT_CONFIG, MAC },
        rules.lazygit_config_candidates(getenv_of({ HOME = "/h", XDG_CONFIG_HOME = "" }))
      )
      assert.are.same({}, rules.lazygit_config_candidates(getenv_of({})))
    end)

    it("uses $XDG_CONFIG_HOME/lazygit/config.yml first when it exists", function()
      local env = getenv_of({ HOME = "/h", XDG_CONFIG_HOME = "/x" })
      assert.are.same({ XDG }, rules.lazygit_user_configs(env, exists_of({ XDG, DOT_CONFIG, MAC })))
    end)

    it("uses ~/.config/lazygit/config.yml without XDG_CONFIG_HOME (the server env may lack it)", function()
      local env = getenv_of({ HOME = "/h" })
      assert.are.same({ DOT_CONFIG }, rules.lazygit_user_configs(env, exists_of({ DOT_CONFIG, MAC })))
      -- XDG_CONFIG_HOME set but holding no config: the next place still counts.
      env = getenv_of({ HOME = "/h", XDG_CONFIG_HOME = "/x" })
      assert.are.same({ DOT_CONFIG }, rules.lazygit_user_configs(env, exists_of({ DOT_CONFIG })))
    end)

    it("uses the macOS place when it is the only one", function()
      assert.are.same({ MAC }, rules.lazygit_user_configs(getenv_of({ HOME = "/h" }), exists_of({ MAC })))
    end)

    it("uses $CONFIG_DIR/config.yml before the others", function()
      local env = getenv_of({ HOME = "/h", CONFIG_DIR = "/c", XDG_CONFIG_HOME = "/x" })
      assert.are.same({ "/c/config.yml" }, rules.lazygit_user_configs(env, exists_of({ "/c/config.yml", XDG, MAC })))
    end)

    it("uses only the existing absolute files of LG_CONFIG_FILE when it is set", function()
      local env = getenv_of({ HOME = "/h", LG_CONFIG_FILE = "/a.yml, /missing.yml,rel.yml,,/b.yml" })
      assert.are.same(
        { "/a.yml", "/b.yml" },
        rules.lazygit_user_configs(env, exists_of({ "/a.yml", "/b.yml", "rel.yml", MAC }))
      )
      -- Lazygit reads only LG_CONFIG_FILE when it is set, so nothing else is added.
      env = getenv_of({ HOME = "/h", LG_CONFIG_FILE = "/missing.yml" })
      assert.are.same({}, rules.lazygit_user_configs(env, exists_of({ MAC })))
    end)

    it("ignores an empty LG_CONFIG_FILE", function()
      local env = getenv_of({ HOME = "/h", LG_CONFIG_FILE = "" })
      assert.are.same({ MAC }, rules.lazygit_user_configs(env, exists_of({ MAC })))
    end)

    it("gives an empty list when no config exists", function()
      assert.are.same({}, rules.lazygit_user_configs(getenv_of({ HOME = "/h", XDG_CONFIG_HOME = "/x" }), exists_of({})))
      assert.are.same({}, rules.lazygit_user_configs(getenv_of({}), exists_of({ MAC })))
    end)
  end)

  it("validates name and op", function()
    assert.is_nil(rules.check_args("lazygit", "flip"))
    assert.matches("name must be", rules.check_args("vim", "show"))
    assert.matches("op must be", rules.check_args("shell", "open"))
    assert.matches("op=flip works only for name=lazygit", rules.check_args("claude", "flip"))
    assert.matches("name must be", rules.check_args(nil, "show"))
  end)
end)

describe("bridge_panel against a stub rex", function()
  local saved_rex, saved_state, saved_home, restore_path
  local stub, fake, dir, home, m, run
  -- Variables that move the user's Lazygit config. Cleared for each test, so the
  -- developer's own environment cannot change the results.
  local LAZYGIT_ENV = { "LG_CONFIG_FILE", "CONFIG_DIR", "XDG_CONFIG_HOME" }
  local saved_lazygit_env = {}

  local CTX = { block_id = "block:nvim", origin = "key", session_id = "session:1", client_id = "client:1" }

  ---@param opts? table  setup() options
  local function start(opts)
    m = load_module()
    m.setup(opts)
    run = stub.actions.bridge_panel.run
  end

  ---@param method string
  ---@return table[] args of each call to method
  local function calls_of(method)
    local found = {}
    for _, c in ipairs(fake.calls) do
      if c.method == method then
        table.insert(found, c.args)
      end
    end
    return found
  end

  ---@return string
  local function log_text()
    return h.read(dir .. "/rex.log") or ""
  end

  before_each(function()
    saved_rex = _G.rex
    saved_state = vim.env.REX_BRIDGE_STATE
    saved_home = vim.env.HOME
    stub = make_rex_stub()
    fake = install_fake_session(stub)
    _G.rex = stub
    local base = h.scratch_dir("rex-panel")
    dir = base .. "/state"
    home = base .. "/home"
    vim.fn.mkdir(home, "p")
    vim.env.REX_BRIDGE_STATE = dir
    vim.env.HOME = home -- no Lazygit config.yml unless a test writes one
    for _, name in ipairs(LAZYGIT_ENV) do
      saved_lazygit_env[name] = vim.env[name]
      vim.env[name] = nil
    end
    restore_path = use_module_path()
    start()
  end)

  after_each(function()
    _G.rex = saved_rex
    vim.env.REX_BRIDGE_STATE = saved_state
    vim.env.HOME = saved_home
    for _, name in ipairs(LAZYGIT_ENV) do
      vim.env[name] = saved_lazygit_env[name]
    end
    restore_path()
  end)

  describe("create", function()
    it("creates Lazygit in the git root of the focused block, float mode, focused", function()
      local r = run(CTX, { name = "lazygit", op = "toggle" })
      assert.are.equal("created", r.action)
      assert.are.equal("float", r.mode)
      assert.are.equal("/work/repo", r.cwd)
      local args = calls_of("new_layer")[1]
      assert.are.same({
        window_id = "window:1",
        bounds = { 0.075, 0.06, 0.85, 0.88 },
        focus = true,
        layout = {
          block = {
            flavor = "com.superlogical.terminal.shell",
            label = "lazygit",
            options = {
              cwd = "/work/repo",
              command = { "lazygit", "--use-config-file", vim.fn.getcwd() .. "/lazygit/bridge.yml" },
              interactive = false,
              env = { REX_BRIDGE_PANEL = "lazygit" },
            },
          },
        },
      }, args)
      assert.are.same(
        { "/usr/bin/git", "-C", "/work/repo/src", "rev-parse", "--show-toplevel" },
        stub.execs[#stub.execs]
      )
    end)

    ---Write a Lazygit config.yml in dir.
    ---@param cfg_dir string
    ---@return string path
    local function write_lazygit_config(cfg_dir)
      vim.fn.mkdir(cfg_dir, "p")
      h.write(cfg_dir .. "/config.yml", "git:\n  autoFetch: false\n")
      return cfg_dir .. "/config.yml"
    end

    ---The --use-config-file value of the last Lazygit create.
    ---@return string
    local function lazygit_files()
      local all = calls_of("new_layer")
      local command = all[#all].layout.block.options.command
      assert.are.equal("--use-config-file", command[2])
      return command[3]
    end

    local function bridge_yml()
      return vim.fn.getcwd() .. "/lazygit/bridge.yml"
    end

    it("puts the user's Lazygit config.yml first when it exists (macOS place)", function()
      local cfg = write_lazygit_config(home .. "/Library/Application Support/lazygit")
      run(CTX, { name = "lazygit", op = "show" })
      local command = calls_of("new_layer")[1].layout.block.options.command
      assert.are.same({ "lazygit", "--use-config-file", cfg .. "," .. bridge_yml() }, command)
    end)

    it("finds the user's config in ~/.config/lazygit before the macOS place", function()
      write_lazygit_config(home .. "/Library/Application Support/lazygit")
      local cfg = write_lazygit_config(home .. "/.config/lazygit")
      run(CTX, { name = "lazygit", op = "show" })
      assert.are.equal(cfg .. "," .. bridge_yml(), lazygit_files())
    end)

    it("finds the user's config in $XDG_CONFIG_HOME/lazygit", function()
      write_lazygit_config(home .. "/.config/lazygit")
      local cfg = write_lazygit_config(home .. "/xdg/lazygit")
      vim.env.XDG_CONFIG_HOME = home .. "/xdg"
      run(CTX, { name = "lazygit", op = "show" })
      assert.are.equal(cfg .. "," .. bridge_yml(), lazygit_files())
    end)

    it("passes the existing files of LG_CONFIG_FILE", function()
      local a = write_lazygit_config(home .. "/a")
      local b = write_lazygit_config(home .. "/b")
      write_lazygit_config(home .. "/.config/lazygit")
      vim.env.LG_CONFIG_FILE = a .. "," .. home .. "/missing.yml," .. b
      run(CTX, { name = "lazygit", op = "show" })
      assert.are.equal(a .. "," .. b .. "," .. bridge_yml(), lazygit_files())
    end)

    it("fails the create, frees the lock and creates nothing when the repo dir is unknown", function()
      m.repo_dir = function()
        return nil, "no path"
      end
      assert.has_error(function()
        run(CTX, { name = "lazygit", op = "show" })
      end, "cannot find lazygit/bridge.yml: no path")
      assert.are.same({}, calls_of("new_layer"))
      assert.is_true(m.begin("window:1lazygit"), "finish() ran")
      -- Panels with no Lazygit config do not need the repo dir.
      assert.are.equal("created", run(CTX, { name = "shell", op = "show" }).action)
    end)

    it("saves no flipped mode when the repo dir is unknown", function()
      m.repo_dir = function()
        return nil, "no path"
      end
      assert.has_error(function()
        run(CTX, { name = "lazygit", op = "flip" })
      end, "cannot find lazygit/bridge.yml: no path")
      assert.is_nil(h.read(dir .. "/rex-state.json"))
    end)

    it("creates the Claude panel interactive with DISABLE_AUTO_UPDATE, and the drawer with no command", function()
      run(CTX, { name = "claude", op = "toggle" })
      run(CTX, { name = "shell", op = "toggle" })
      local claude, shell = calls_of("new_layer")[1], calls_of("new_layer")[2]
      assert.are.same({ 0.52, 0.05, 0.45, 0.88 }, claude.bounds)
      assert.are.same({
        cwd = "/work/repo",
        command = { "claude" },
        interactive = true,
        env = { REX_BRIDGE_PANEL = "claude", DISABLE_AUTO_UPDATE = "true" },
      }, claude.layout.block.options)
      assert.are.equal("shell drawer", shell.layout.block.label)
      assert.are.same({ 0, 0.6, 1, 0.4 }, shell.bounds)
      assert.are.same({ cwd = "/work/repo", env = { REX_BRIDGE_PANEL = "shell" } }, shell.layout.block.options)
    end)

    it("ensure creates without focus", function()
      local r = run(CTX, { name = "claude", op = "ensure" })
      assert.are.equal("created", r.action)
      assert.is_false(calls_of("new_layer")[1].focus)
    end)
  end)

  describe("create cwd", function()
    local function created_cwd()
      local all = calls_of("new_layer")
      return all[#all].layout.block.options.cwd
    end

    it("uses an explicit cwd, raised to its git root", function()
      run(CTX, { name = "shell", op = "show", cwd = "/work/repo/a/b" })
      assert.are.equal("/work/repo", created_cwd())
      assert.are.same({}, calls_of("process"), "explicit cwd needs no process call")
    end)

    it("keeps a cwd that is not in a git work tree", function()
      run(CTX, { name = "shell", op = "show", cwd = "/elsewhere" })
      assert.are.equal("/elsewhere", created_cwd())
    end)

    it("uses the focused block's foreground cwd when no cwd is given", function()
      fake.processes["block:nvim"].foreground.cwd = "/tmp/notes"
      run(CTX, { name = "shell", op = "show" })
      assert.are.equal("/tmp/notes", created_cwd())
    end)

    it("uses the window's focused block when ctx.block_id is not in the window", function()
      fake.processes["block:nvim"].foreground.cwd = "/work/repo/x"
      run({ block_id = "block:gone" }, { name = "shell", op = "show" })
      assert.are.equal("/work/repo", created_cwd())
    end)

    it("falls back to HOME when the process cannot be read, and logs why", function()
      fake.processes["block:nvim"] = nil
      run(CTX, { name = "shell", op = "show" })
      assert.are.equal(home, created_cwd())
      assert.matches("WARN bridge_panel: cannot read the focused block's cwd", log_text())
    end)

    it("logs a git timeout and keeps the cwd", function()
      stub.exec_override = function(argv)
        if argv[1] == "/usr/bin/git" and argv[2] == "-C" then
          return { code = -1, ok = false, signal = "SIGTERM", timed_out = true, stdout = "", stderr = "" }
        end
      end
      run(CTX, { name = "shell", op = "show", cwd = "/work/repo/slow" })
      assert.are.equal("/work/repo/slow", created_cwd())
      assert.matches("git rev%-parse timed out after 2 s", log_text())
    end)
  end)

  describe("toggle, show, hide and ensure on a found panel", function()
    it("cycles create -> hidden -> shown -> hidden", function()
      assert.are.equal("created", run(CTX, { name = "lazygit", op = "toggle" }).action)
      local r = run(CTX, { name = "lazygit", op = "toggle" })
      assert.are.equal("hidden", r.action)
      assert.are.equal("focused", r.state)
      r = run(CTX, { name = "lazygit", op = "toggle" })
      assert.are.equal("shown", r.action)
      assert.are.equal("minimized", r.state)
      assert.are.equal("hidden", run(CTX, { name = "lazygit", op = "toggle" }).action)
      assert.are.equal(1, #calls_of("new_layer"))
      assert.are.same({}, calls_of("resize_layer"), "show and toggle never resize")
    end)

    it("raises a visible panel that does not have focus", function()
      run(CTX, { name = "shell", op = "toggle" })
      fake.view.windows[1].focused_block_id = "block:nvim"
      local r = run(CTX, { name = "shell", op = "toggle" })
      assert.are.equal("focused", r.action)
      assert.are.equal("visible", r.state)
      local last = calls_of("set_layer_state")[1]
      assert.are.same({ layer_id = r.layer_id, state = "normal", focus = true }, last)
    end)

    it("hide does nothing on a missing or minimized panel", function()
      assert.are.equal("nothing", run(CTX, { name = "lazygit", op = "hide" }).action)
      fake.add_float("lazygit", { state = "minimized" })
      assert.are.equal("nothing", run(CTX, { name = "lazygit", op = "hide" }).action)
      assert.are.same({}, fake.changes())
    end)

    it("ensure reports a found panel and changes nothing", function()
      fake.add_float("shell drawer", { state = "minimized" })
      local r = run(CTX, { name = "shell", op = "ensure" })
      assert.are.equal("exists", r.action)
      assert.are.equal("minimized", r.state)
      assert.are.same({}, fake.changes())
    end)

    it("turns the last-visible-panes failure into the user message", function()
      fake.view.windows[1].layers[1].blocks = {} -- the tiled layer is empty
      local _, block_id = fake.add_float("claude")
      fake.view.windows[1].focused_block_id = block_id
      assert.has_error(function()
        run({ block_id = block_id }, { name = "claude", op = "hide" })
      end, "Nothing behind this panel. Open Neovim or a shell first.")
      assert.matches("ERROR bridge_panel: Nothing behind this panel", log_text())
    end)

    it("reports other Rex failures with the method name", function()
      run(CTX, { name = "shell", op = "toggle" })
      fake.fail.set_layer_state = "layer is busy"
      assert.has_error(function()
        run(CTX, { name = "shell", op = "toggle" })
      end, "set_layer_state minimized failed: layer is busy")
    end)

    it("fails clearly when session.view fails", function()
      fake.fail.view = "session gone"
      assert.has_error(function()
        run(CTX, { name = "shell", op = "toggle" })
      end, "session.view failed: session gone")
    end)
  end)

  describe("docked panels (found, never duplicated)", function()
    it("focuses a docked panel instead of creating one", function()
      local _, block_id = fake.add_float("lazygit", { kind = "tiled" })
      local r = run(CTX, { name = "lazygit", op = "show" })
      assert.are.equal("focused", r.action)
      assert.are.equal("docked", r.state)
      assert.are.same({ { block_id = block_id } }, calls_of("focus_block"))
      assert.are.same({}, calls_of("new_layer"))
      assert.are.same({}, calls_of("process"), "docked panels are not leftover-checked")
    end)

    it("toggle on a focused docked panel does nothing yet, and says so", function()
      local _, block_id = fake.add_float("shell drawer", { kind = "tiled" })
      fake.view.windows[1].focused_block_id = block_id
      local r = run(CTX, { name = "shell", op = "toggle" })
      assert.are.equal("nothing", r.action)
      assert.are.equal("the docked panel has focus; going back to Neovim from it is not available yet", r.reason)
      assert.are.equal("nothing", run(CTX, { name = "shell", op = "hide" }).action)
      assert.are.same({}, fake.changes())
    end)
  end)

  describe("float or side", function()
    local function saved_mode()
      local text = h.read(dir .. "/rex-state.json")
      return text and vim.json.decode(text).lazygit_mode or nil
    end

    it("creates in the saved mode", function()
      vim.fn.mkdir(dir, "p")
      h.write(dir .. "/rex-state.json", '{"lazygit_mode":"side"}')
      local r = run(CTX, { name = "lazygit", op = "toggle" })
      assert.are.equal("side", r.mode)
      assert.are.same({ 0.55, 0, 0.45, 1 }, calls_of("new_layer")[1].bounds)
    end)

    it("flip saves the other mode and resizes the visible panel", function()
      run(CTX, { name = "lazygit", op = "toggle" })
      local r = run(CTX, { name = "lazygit", op = "flip" })
      assert.are.equal("flipped", r.action)
      assert.are.equal("side", r.mode)
      assert.are.equal("side", saved_mode())
      assert.is_nil(vim.uv.fs_stat(dir .. "/rex-state.json.tmp"))
      assert.are.same({ { layer_id = r.layer_id, bounds = { 0.55, 0, 0.45, 1 } } }, calls_of("resize_layer"))
      assert.are.same({}, calls_of("set_layer_state"), "a visible panel is only resized")
      r = run(CTX, { name = "lazygit", op = "flip" })
      assert.are.equal("float", r.mode)
      assert.are.equal("float", saved_mode())
    end)

    it("flip shows a minimized panel after resizing it", function()
      local layer = fake.add_float("lazygit", { state = "minimized" })
      fake.processes[layer.blocks[1].block_id] = { foreground = { name = "lazygit" } }
      local r = run(CTX, { name = "lazygit", op = "flip" })
      assert.are.equal("flipped", r.action)
      assert.are.same(
        { "process", "resize_layer", "set_layer_state" },
        vim.tbl_map(function(c)
          return c.method
        end, vim.list_slice(fake.calls, 2))
      )
    end)

    it("flip creates a missing panel in the new mode", function()
      local r = run(CTX, { name = "lazygit", op = "flip" })
      assert.are.equal("flipped", r.action)
      assert.is_true(r.created)
      assert.are.same({ 0.55, 0, 0.45, 1 }, calls_of("new_layer")[1].bounds)
      assert.are.equal("side", saved_mode())
    end)

    it("flip on a missing panel saves nothing when another run holds the lock (busy)", function()
      assert.is_true(m.begin("window:1lazygit"))
      local r = run(CTX, { name = "lazygit", op = "flip" })
      assert.are.equal("busy", r.action)
      assert.are.equal("float", r.mode, "reports the saved mode, not the unsaved flip")
      assert.is_nil(saved_mode())
    end)

    it("flip saves nothing when the panel appeared before its create", function()
      stub.exec_override = function(argv)
        if argv[1] == "/usr/bin/git" and argv[2] == "-C" and fake.layer("layer:1") == nil then
          local layer = fake.add_float("lazygit") -- another run created it meanwhile
          fake.processes[layer.blocks[1].block_id] = { foreground = { name = "lazygit" } }
        end
      end
      local r = run(CTX, { name = "lazygit", op = "flip" })
      assert.are.equal("focused", r.action)
      assert.are.equal("float", r.mode)
      assert.is_nil(saved_mode())
      assert.are.same({}, calls_of("new_layer"))
    end)

    it("flip on a docked panel changes nothing, not even the mode", function()
      fake.add_float("lazygit", { kind = "tiled" })
      assert.are.equal("nothing", run(CTX, { name = "lazygit", op = "flip" }).action)
      assert.is_nil(saved_mode())
    end)

    it("uses float and logs when the state file is bad", function()
      vim.fn.mkdir(dir, "p")
      h.write(dir .. "/rex-state.json", "{not json")
      assert.are.equal("float", run(CTX, { name = "lazygit", op = "show" }).mode)
      assert.matches("WARN bridge_panel: using the default lazygit_mode: .*not valid JSON", log_text())
    end)

    it("fails the flip when the mode cannot be saved", function()
      stub.exec_override = function(argv)
        if argv[1] == "/bin/mkdir" then
          return { code = 1, ok = false, stdout = "", stderr = "mkdir: Permission denied" }
        end
      end
      assert.has_error(function()
        run(CTX, { name = "lazygit", op = "flip" })
      end)
    end)
  end)

  describe("leftover check", function()
    it("replaces a lazygit-labelled float whose foreground is a plain shell", function()
      local layer = fake.add_float("lazygit")
      fake.processes[layer.blocks[1].block_id] = { foreground = { argv0 = "-zsh", name = "zsh" } }
      local r = run(CTX, { name = "lazygit", op = "toggle" })
      assert.are.equal("created", r.action)
      assert.is_true(r.replaced)
      assert.are.same({ { layer_id = layer.layer_id } }, calls_of("close_layer"))
      assert.is_true(calls_of("new_layer")[1].focus)
      -- New panel first, then close: closing the focused leftover could restore a
      -- minimized float through Rex's focus history.
      assert.are.same({ "new_layer", "close_layer" }, fake.changes())
    end)

    it("never closes a leftover whose layer holds other panes, and logs why", function()
      local layer = fake.add_float("lazygit", { others = { "my work" } })
      fake.processes[layer.blocks[1].block_id] = { foreground = { argv0 = "-zsh", name = "zsh" } }
      local r = run(CTX, { name = "lazygit", op = "show" })
      assert.are.equal("focused", r.action)
      assert.are.equal(layer.layer_id, r.layer_id)
      assert.is_nil(r.replaced)
      assert.matches("its layer holds 1 other pane%(s%); it was not replaced", r.reason)
      assert.are.same({}, calls_of("close_layer"))
      assert.are.same({}, calls_of("new_layer"))
      assert.are.equal(2, #fake.layer(layer.layer_id).blocks)
      assert.matches(
        "WARN bridge_panel: the lazygit panel does not run lazygit, but its layer holds 1 other",
        log_text()
      )
    end)

    it("keeps a shared claude leftover on ensure and on flip of a shared lazygit leftover", function()
      local claude = fake.add_float("claude", { state = "minimized", others = { "notes" } })
      fake.processes[claude.blocks[1].block_id] = { foreground = { name = "zsh" } }
      local r = run(CTX, { name = "claude", op = "ensure" })
      assert.are.equal("exists", r.action)
      assert.is_string(r.reason)
      local lg = fake.add_float("lazygit", { others = { "a", "b" } })
      fake.processes[lg.blocks[1].block_id] = { last_exit = { exit_code = 0 } }
      r = run(CTX, { name = "lazygit", op = "flip" })
      assert.are.equal("flipped", r.action)
      assert.matches("holds 2 other pane%(s%)", r.reason)
      assert.are.same({}, calls_of("close_layer"))
    end)

    it("re-checks the block count inside the lock and keeps a leftover split meanwhile", function()
      local layer = fake.add_float("lazygit")
      fake.processes[layer.blocks[1].block_id] = { foreground = { name = "zsh" } }
      local split = false
      stub.exec_override = function(argv)
        if argv[1] == "/usr/bin/git" and argv[2] == "-C" and not split then
          split = true -- the user split the leftover while the cwd was worked out
          table.insert(fake.layer(layer.layer_id).blocks, { block_id = "block:late", label = "late" })
        end
      end
      local r = run(CTX, { name = "lazygit", op = "toggle" })
      assert.is_true(split)
      assert.are.equal("focused", r.action)
      assert.matches("it was not replaced", r.reason)
      assert.are.same({}, calls_of("close_layer"))
      assert.are.same({}, calls_of("new_layer"))
      assert.is_true(m.begin("window:1lazygit"), "finish() ran")
    end)

    it("returns the new panel with replaced = false when closing the leftover fails", function()
      local layer = fake.add_float("lazygit")
      fake.processes[layer.blocks[1].block_id] = { foreground = { name = "zsh" } }
      fake.fail.close_layer = "boom"
      local r = run(CTX, { name = "lazygit", op = "show" })
      assert.are.equal("created", r.action)
      assert.is_true(r.created)
      assert.is_false(r.replaced)
      assert.are_not.equal(layer.layer_id, r.layer_id)
      assert.matches("close_layer of the leftover layer " .. layer.layer_id .. " failed: boom", r.reason)
      assert.matches("WARN bridge_panel: the new panel is layer " .. r.layer_id .. ", but close_layer", log_text())
      assert.is_nil(log_text():find("ERROR", 1, true))
      assert.are.equal(1, #calls_of("new_layer"))
      assert.is_true(m.begin("window:1lazygit"), "finish() ran")
    end)

    it("forgets create times older than the startup grace when it records a new one", function()
      local panel_mod = require("rex_bridge.panel")
      local grace = panel_mod.STARTUP_GRACE_S
      local created_at = { ["layer:old"] = 100, ["layer:edge"] = 200 - grace, ["layer:young"] = 195 }
      panel_mod.remember_created(created_at, "layer:new", 200)
      assert.are.same({ ["layer:edge"] = 200 - grace, ["layer:young"] = 195, ["layer:new"] = 200 }, created_at)
    end)

    it("replaces a panel whose program ended (process has only last_exit)", function()
      local layer = fake.add_float("lazygit", { state = "minimized" })
      fake.processes[layer.blocks[1].block_id] = { home = "/h", last_exit = { exit_code = 1, error = "exit status 1" } }
      assert.is_true(run(CTX, { name = "lazygit", op = "show" }).replaced)
    end)

    it("keeps Lazygit when it is the foreground or an ancestor of it", function()
      local layer = fake.add_float("lazygit", { state = "minimized" })
      local block_id = layer.blocks[1].block_id
      fake.processes[block_id] = { foreground = { name = "lazygit" } }
      assert.are.equal("shown", run(CTX, { name = "lazygit", op = "toggle" }).action)
      fake.view.windows[1].focused_block_id = "block:nvim"
      fake.processes[block_id] = { foreground = { name = "nvim" }, ancestors = { { name = "lazygit" } } }
      assert.are.equal("focused", run(CTX, { name = "lazygit", op = "show" }).action)
      assert.are.same({}, calls_of("close_layer"))
    end)

    it("trusts a panel this load created a moment ago (its shell is still starting)", function()
      local r = run(CTX, { name = "lazygit", op = "toggle" })
      fake.processes[r.block_id] = { foreground = { argv0 = "-zsh", name = "zsh" } }
      fake.view.windows[1].focused_block_id = "block:nvim"
      assert.are.equal("focused", run(CTX, { name = "lazygit", op = "toggle" }).action)
      assert.are.same({}, calls_of("close_layer"))
    end)

    it("keeps the panel and logs when the process cannot be read", function()
      fake.add_float("lazygit", { state = "minimized" })
      assert.are.equal("shown", run(CTX, { name = "lazygit", op = "show" }).action)
      assert.matches("leftover check skipped: process of block:%d+: no process for", log_text())
    end)

    it("does not check on hide", function()
      local layer = fake.add_float("lazygit")
      fake.processes[layer.blocks[1].block_id] = { foreground = { name = "zsh" } }
      assert.are.equal("hidden", run(CTX, { name = "lazygit", op = "hide" }).action)
      assert.are.same({}, calls_of("process"))
    end)

    it("replaces a claude panel showing a plain shell on ensure, without focus", function()
      local layer = fake.add_float("claude", { state = "minimized" })
      fake.processes[layer.blocks[1].block_id] = { foreground = { argv0 = "-zsh", name = "zsh" } }
      local r = run(CTX, { name = "claude", op = "ensure" })
      assert.are.equal("created", r.action)
      assert.is_true(r.replaced)
      assert.is_false(calls_of("new_layer")[1].focus)
    end)

    it("keeps a claude panel whose shell runs under Claude (a Bash tool), and never checks on toggle", function()
      local layer = fake.add_float("claude", { state = "minimized" })
      local block_id = layer.blocks[1].block_id
      fake.processes[block_id] =
        { foreground = { name = "bash" }, ancestors = { { argv0 = "claude", name = "2.1.337" } } }
      assert.are.equal("exists", run(CTX, { name = "claude", op = "ensure" }).action)
      fake.processes[block_id] = { foreground = { name = "zsh" } }
      assert.are.equal("shown", run(CTX, { name = "claude", op = "toggle" }).action)
      assert.are.same({}, calls_of("close_layer"))
    end)
  end)

  describe("one create at a time", function()
    it("returns busy while the window's key is taken, and creates nothing", function()
      assert.is_true(m.begin("window:1lazygit"))
      local r = run(CTX, { name = "lazygit", op = "toggle" })
      assert.are.equal("busy", r.action)
      assert.are.same({}, calls_of("new_layer"))
      assert.is_true(m.begin("window:1claude"), "other panels are not blocked")
    end)

    it("uses a panel that appeared while the cwd was worked out, and frees the lock", function()
      local appeared = nil
      stub.exec_override = function(argv)
        if argv[1] == "/usr/bin/git" and argv[2] == "-C" and appeared == nil then
          appeared = fake.add_float("shell drawer") -- another run created it meanwhile
        end
      end
      local r = run(CTX, { name = "shell", op = "toggle" })
      assert.are.equal("focused", r.action)
      assert.are.equal(appeared.layer_id, r.layer_id)
      assert.are.same({}, calls_of("new_layer"))
      assert.is_true(m.begin("window:1shell"), "finish() ran")
    end)

    it("frees the lock when new_layer fails, then raises", function()
      fake.fail.new_layer = "too many blocks"
      assert.has_error(function()
        run(CTX, { name = "shell", op = "toggle" })
      end, "new_layer failed: too many blocks")
      assert.is_true(m.begin("window:1shell"))
    end)
  end)

  describe("arguments", function()
    it("rejects a bad name, op or flip target", function()
      assert.has_error(function()
        run(CTX, { name = "vim", op = "show" })
      end, "name must be lazygit, claude or shell, got vim")
      assert.has_error(function()
        run(CTX, { name = "shell", op = "open" })
      end, "op must be toggle, show, hide, ensure or flip, got open")
      assert.has_error(function()
        run(CTX, { name = "shell", op = "flip" })
      end, "op=flip works only for name=lazygit (float <-> side)")
      assert.has_error(function()
        run(CTX, {})
      end)
    end)

    it("refuses the test-only args without test_actions", function()
      assert.has_error(function()
        run(CTX, { name = "lazygit", op = "show", bin_dir = "/tmp/bin" })
      end, "bin_dir and test_delay are for scratch-server tests only (setup test_actions)")
      assert.are.same({}, calls_of("new_layer"))
    end)

    it("with test_actions, runs stubs from bin_dir and refuses a relative one", function()
      _G.rex = make_rex_stub()
      stub = _G.rex
      fake = install_fake_session(stub)
      start({ test_actions = true })
      run(CTX, { name = "claude", op = "show", bin_dir = "/scratch/bin" })
      assert.are.same({ "/scratch/bin/claude" }, calls_of("new_layer")[1].layout.block.options.command)
      assert.has_error(function()
        run(CTX, { name = "lazygit", op = "show", bin_dir = "bin" })
      end, "bin_dir must be an absolute path")
    end)
  end)
end)
