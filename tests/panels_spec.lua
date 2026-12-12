-- lua/rex-bridge/panels.lua with the fake runner (no real rex is spawned).

local h = dofile("tests/helpers.lua")
local panels = require("rex-bridge.panels")
local rex = require("rex-bridge.rex")

local BLOCK = "block:01a20a62-5a24-7320-a7ce-a65f4c07aca6"
local BIN = "/fake/bin/rex"

---@param responses table[]
---@return FakeRun[]
local function use_fake(responses)
  local runner, runs = h.fake_runner(responses)
  assert.is_true(rex.configure({ bin = BIN, block = BLOCK, runner = runner }))
  return runs
end

---A git work tree with a file in a subdir; returns root and the file path.
---@return string root
---@return string file
local function make_repo()
  local root = vim.fs.normalize(vim.uv.fs_realpath(h.scratch_dir("panels-repo")))
  assert(vim.fn.mkdir(root .. "/.git", "p") == 1)
  assert(vim.fn.mkdir(root .. "/src/deep", "p") == 1)
  local file = root .. "/src/deep/a.lua"
  h.write(file, "return 1\n")
  return root, file
end

describe("rex-bridge.panels", function()
  local notes, restore_notify, saved_cwd, saved_snacks

  before_each(function()
    notes, restore_notify = h.capture_notify()
    saved_cwd = vim.fn.getcwd()
    saved_snacks = rawget(_G, "Snacks")
  end)

  after_each(function()
    restore_notify()
    rex.reset()
    vim.cmd("silent! %bwipeout!")
    vim.cmd.cd(saved_cwd)
    rawset(_G, "Snacks", saved_snacks)
  end)

  describe("root()", function()
    it("is the git root of the current buffer", function()
      local root, file = make_repo()
      vim.cmd.edit(vim.fn.fnameescape(file))
      assert.are.equal(root, panels.root())
    end)

    it("is the git root of the cwd for a buffer without a file", function()
      local root = make_repo()
      vim.cmd.cd(vim.fn.fnameescape(root .. "/src"))
      vim.cmd.enew()
      assert.are.equal(root, panels.root())
    end)

    it("is the cwd when nothing is in a work tree", function()
      local plain = vim.fs.normalize(vim.uv.fs_realpath(h.scratch_dir("panels-plain")))
      vim.cmd.cd(vim.fn.fnameescape(plain))
      vim.cmd.enew()
      -- The scratch dir may sit inside a work tree on some machines; only check the
      -- fallback when it does not.
      if vim.fs.root(plain, ".git") == nil then
        assert.are.equal(plain, panels.root())
      end
    end)
  end)

  describe("inside Rex", function()
    it("runs bridge_panel name=<name> op=show cwd=<root> through rex do", function()
      local root, file = make_repo()
      vim.cmd.edit(vim.fn.fnameescape(file))
      local runs = use_fake({ { code = 0, stdout = '{"action":"created","layer_id":"layer:1"}', stderr = "" } })
      panels.show("lazygit")
      assert.is_true(h.wait_for(function()
        return #runs == 1
      end))
      local cmd = runs[1].cmd
      assert.are.same(
        { "do", "--json", "-s", BLOCK, "-b", BLOCK, "bridge_panel", "--args", "-" },
        vim.list_slice(cmd, 5)
      )
      assert.are.same({ name = "lazygit", op = "show", cwd = root }, vim.json.decode(runs[1].opts.stdin))
      vim.wait(50)
      assert.are.same({}, notes, "success is silent")
    end)

    it("notifies the action's error message", function()
      use_fake({
        { code = 1, stdout = "", stderr = "Error: Nothing behind this panel. Open Neovim or a shell first.\n" },
      })
      panels.show("claude")
      assert.is_true(h.wait_for(function()
        return #notes == 1
      end))
      assert.are.equal(vim.log.levels.ERROR, notes[1].level)
      assert.matches("bridge_panel claude failed %(exit_1%): Error: Nothing behind this panel", notes[1].msg)
    end)

    it("tells the user when another create is running (busy)", function()
      use_fake({ { code = 0, stdout = '{"action":"busy"}', stderr = "" } })
      panels.show("shell")
      assert.is_true(h.wait_for(function()
        return #notes == 1
      end))
      assert.are.equal(vim.log.levels.INFO, notes[1].level)
      assert.matches("the shell panel is being created", notes[1].msg)
    end)

    it("reports a reply that is not a bridge_panel result", function()
      use_fake({ { code = 0, stdout = "[1]", stderr = "" } })
      panels.show("lazygit")
      assert.is_true(h.wait_for(function()
        return #notes == 1
      end))
      assert.matches("unexpected reply", notes[1].msg)
    end)

    it("refuses an unknown panel name without spawning", function()
      local runs = use_fake({})
      panels.show("vim")
      assert.are.equal(0, #runs)
      assert.matches("unknown panel", notes[1].msg)
    end)
  end)

  describe("outside Rex", function()
    it("opens Lazygit with Snacks.lazygit({ cwd = root })", function()
      local root, file = make_repo()
      vim.cmd.edit(vim.fn.fnameescape(file))
      local got = nil
      rawset(_G, "Snacks", {
        lazygit = function(opts)
          got = opts
        end,
      })
      panels.show("lazygit")
      assert.are.same({ cwd = root }, got)
      assert.are.same({}, notes)
    end)

    it("notifies when Snacks.lazygit raises", function()
      rawset(_G, "Snacks", {
        lazygit = function()
          error("no lazygit binary")
        end,
      })
      panels.show("lazygit")
      assert.matches("Snacks.lazygit failed: .*no lazygit binary", notes[1].msg)
      assert.are.equal(vim.log.levels.ERROR, notes[1].level)
    end)

    it("says so when Snacks is not loaded", function()
      rawset(_G, "Snacks", nil)
      panels.show("lazygit")
      assert.matches("Snacks.nvim is not loaded", notes[1].msg)
    end)

    it("says the Claude and shell panels need Rex", function()
      panels.show("claude")
      panels.show("shell")
      assert.matches("the claude panel needs Rex", notes[1].msg)
      assert.matches("the shell panel needs Rex", notes[2].msg)
    end)
  end)
end)
