local config = require("rex-bridge.config")

describe("config.resolve", function()
  it("returns the defaults for nil", function()
    local cfg, errs = config.resolve(nil)
    assert.are.same({}, errs)
    assert.are.same(config.defaults, cfg)
  end)

  it("returns the defaults for {}", function()
    local cfg, errs = config.resolve({})
    assert.are.same({}, errs)
    assert.are.same(config.defaults, cfg)
  end)

  it("merges valid options over the defaults without changing the defaults", function()
    local cfg, errs = config.resolve({ log_level = "debug", lock_stale_ms = 2500 })
    assert.are.same({}, errs)
    assert.are.equal("debug", cfg.log_level)
    assert.are.equal(2500, cfg.lock_stale_ms)
    assert.are.equal("at_range", cfg.ref_style)
    assert.are.equal("info", config.defaults.log_level)
  end)

  it("rejects a non-table opts", function()
    local cfg, errs = config.resolve("debug")
    assert.is_nil(cfg)
    assert.are.same({ "opts: expected a table, got string" }, errs)
  end)

  it("reports unknown keys", function()
    local cfg, errs = config.resolve({ log_levl = "debug" })
    assert.is_nil(cfg)
    assert.are.same({ "log_levl: unknown option" }, errs)
  end)

  it("reports a bad enum value", function()
    local cfg, errs = config.resolve({ ref_style = "fancy" })
    assert.is_nil(cfg)
    assert.are.equal(1, #errs)
    assert.matches("^ref_style: expected one of at_range|at_file_plus_lines|plain", errs[1])
  end)

  it("reports bad integers", function()
    for _, bad in ipairs({ 0, -1, 1.5, "5000", 0 / 0 }) do
      local cfg, errs = config.resolve({ lock_stale_ms = bad })
      assert.is_nil(cfg)
      assert.are.equal(1, #errs)
      assert.matches("^lock_stale_ms: expected a positive integer", errs[1])
    end
  end)

  it("rejects lock_stale_ms above the max, including math.huge", function()
    for _, bad in ipairs({ 60001, math.huge }) do
      local cfg, errs = config.resolve({ lock_stale_ms = bad })
      assert.is_nil(cfg)
      assert.are.equal(1, #errs)
      assert.matches("^lock_stale_ms: expected at most 60000", errs[1])
    end
    assert.is_not_nil(config.resolve({ lock_stale_ms = 60000 }))
  end)

  it("lists every error, sorted by key", function()
    local cfg, errs = config.resolve({ zzz = 1, log_level = 3, aaa = true })
    assert.is_nil(cfg)
    assert.are.same({
      "aaa: unknown option",
      "log_level: expected one of debug|info|warn|error, got 3",
      "zzz: unknown option",
    }, errs)
  end)

  it("accepts keymaps = true, false or a table with a prefix", function()
    assert.are.equal(true, config.resolve({ keymaps = true }).keymaps)
    assert.are.equal(false, config.resolve({ keymaps = false }).keymaps)
    assert.are.same({ prefix = "<leader>c" }, config.resolve({ keymaps = { prefix = "<leader>c" } }).keymaps)
  end)

  it("fills the default prefix into keymaps = {}", function()
    local cfg, errs = config.resolve({ keymaps = {} })
    assert.are.same({}, errs)
    assert.are.same({ prefix = "<leader>a" }, cfg.keymaps)
    assert.are.equal(true, config.defaults.keymaps, "the defaults are not changed")
  end)

  it("rejects a bad keymaps value", function()
    local cases = {
      { 1, "^keymaps: expected true, false or a table { prefix = string }, got 1$" },
      { "yes", '^keymaps: expected true, false or a table { prefix = string }, got "yes"$' },
      { { prefix = "" }, '^keymaps%.prefix: expected a non%-empty string, got ""$' },
      { { prefix = 3 }, "^keymaps%.prefix: expected a non%-empty string, got 3$" },
      { { prefx = "<leader>c" }, "^keymaps%.prefx: unknown option$" },
    }
    for _, case in ipairs(cases) do
      local cfg, errs = config.resolve({ keymaps = case[1] })
      assert.is_nil(cfg, vim.inspect(case[1]))
      assert.are.equal(1, #errs)
      assert.matches(case[2], errs[1])
    end
  end)
end)

describe("config.keymap_prefix", function()
  it("gives the prefix for true and a table, nil for false", function()
    assert.are.equal("<leader>a", config.keymap_prefix(true))
    assert.are.equal("<leader>c", config.keymap_prefix({ prefix = "<leader>c" }))
    assert.are.equal("<leader>a", config.keymap_prefix({}))
    assert.is_nil(config.keymap_prefix(false))
  end)
end)
