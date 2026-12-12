-- Headless Neovim driver for scripts/lib/rex-send.inc.sh (sourced by scripts/test-rex.sh). Not a
-- busted spec. Run as:
--   nvim --headless --clean -l tests/rex/send_driver.lua
-- with REX_SERVER / REX_BLOCK of the SCRATCH server only, REX_BRIDGE_STATE and HOME
-- in the scratch dir, and:
--   DRIVER_DIR   where result.json goes
--   STUB_BLOCK   the stub claude's block id
--   STUB_CTL     its control file (this driver writes it: mode, draft, OSC status)
--   STUB_REC     the file where the stub records every byte it receives
--   WORK         the stub's cwd (Claude's cwd); the file to send is WORK/src/app.lua
--
-- Each step sets the stub's state, waits until a fresh `format` shows it, types the
-- real keys (<Space>aa / <Space>aA, mapleader = " "), waits for the send to finish,
-- then compares the exact bytes the stub received in that step (Rex focus reports
-- ESC[I / ESC[O removed) with what must arrive: one bracketed paste and nothing else.
-- The pasted text never ends with a line break (if bracketed paste were off at
-- delivery, Rex would turn it into Enter): a one-item send ends with a space, and
-- gets a space before it when the draft is not empty.

local DRIVER_DEADLINE_MS = 80000

local dir = assert(os.getenv("DRIVER_DIR"), "DRIVER_DIR is required")
local stub = assert(os.getenv("STUB_BLOCK"), "STUB_BLOCK is required")
local ctl = assert(os.getenv("STUB_CTL"), "STUB_CTL is required")
local rec = assert(os.getenv("STUB_REC"), "STUB_REC is required")
local work = assert(os.getenv("WORK"), "WORK is required")
local repo = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")
vim.opt.runtimepath:prepend(repo)
vim.opt.swapfile = false
vim.opt.shadafile = "NONE"
vim.g.mapleader = " "

local result = { steps = {} }
local notes = {}
vim.notify = function(msg)
  table.insert(notes, msg)
end

---@param path string
---@param value table
local function write_json(path, value)
  local fh = assert(io.open(path, "w"))
  assert(fh:write(vim.json.encode(value)))
  assert(fh:close())
end

---@param path string
---@param data string
local function write_file(path, data)
  local fh = assert(io.open(path, "w"))
  assert(fh:write(data))
  assert(fh:close())
end

---@param path string
---@return string
local function read_file(path)
  local fh = io.open(path, "rb")
  if fh == nil then
    return ""
  end
  local data = fh:read("*a") or ""
  fh:close()
  return data
end

local finished = false
local function finish(code)
  if finished then
    return
  end
  finished = true
  result.exit = code
  result.notes = notes
  local loaded_watch = package.loaded["rex-bridge.watch"]
  if loaded_watch ~= nil then
    loaded_watch.stop()
    vim.wait(700) -- SIGTERM, then SIGKILL after rex.lua's grace if needed
  end
  write_json(dir .. "/result.json", result)
  os.exit(code)
end

vim.defer_fn(function()
  result.error = "driver deadline reached"
  finish(3)
end, DRIVER_DEADLINE_MS)

---@param ms integer
---@param pred fun(): boolean
---@return boolean
local function wait(ms, pred)
  return vim.wait(ms, pred, 20)
end

---A fresh format of the stub (through the plugin's one Rex wrapper).
---@return string|nil
local function stub_screen()
  local rex = require("rex-bridge.rex")
  local got, done = nil, false
  rex.block(stub, "format", { format = "text", trim = true }, function(v)
    got = type(v) == "table" and v.content or nil
    done = true
  end)
  wait(3000, function()
    return done
  end)
  return got
end

---@param bytes string
---@return string
local function without_focus_reports(bytes)
  return (bytes:gsub("\27%[I", ""):gsub("\27%[O", ""))
end

local function send_idle()
  local queued, busy = require("rex-bridge.send").pending()
  return queued == 0 and not busy
end

---@class SendStep
---@field name string
---@field title string
---@field ctl string           the stub's control text
---@field shows string         plain text the stub's screen must show first
---@field line integer         first line to select
---@field count integer        lines to select
---@field key string           "aa" or "aA"
---@field want string          exact bytes the stub must receive
---@field held integer         held items after the step
---@field check? fun(step_notes: string[]): boolean, string|nil  extra check (gets this step's notices)

---@param s SendStep
local function run_step(s)
  local send = require("rex-bridge.send")
  local entry = { name = s.name, title = s.title, ok = false }
  table.insert(result.steps, entry)
  write_file(ctl, s.ctl)
  local shown = wait(5000, function()
    local text = stub_screen()
    return text ~= nil and text:find(s.shows, 1, true) ~= nil
  end)
  if not shown then
    entry.error = "the stub never showed " .. s.shows
    entry.screen = stub_screen()
    return
  end
  vim.wait(400) -- let the OSC 7501 status land before the guard reads it
  local before = #read_file(rec)
  local held_before = #send.held()
  local notes_before = #notes
  local keys = ("%dGV%s<Space>%s"):format(s.line, s.count > 1 and ((s.count - 1) .. "j") or "", s.key)
  vim.api.nvim_feedkeys(vim.keycode(keys), "x", false)
  local settled = wait(10000, function()
    return send_idle() and #notes > notes_before
  end)
  vim.wait(500) -- the stub records within 50 ms; Rex delivers before that
  local got = without_focus_reports(read_file(rec):sub(before + 1))
  entry.got = got
  entry.want = s.want
  entry.held = #send.held() - held_before
  entry.notes = vim.list_slice(notes, notes_before + 1)
  entry.mode = vim.api.nvim_get_mode().mode
  local extra_ok, extra_err = true, nil
  if s.check ~= nil then
    extra_ok, extra_err = s.check(entry.notes)
  end
  entry.extra_error = extra_err
  entry.ok = settled and got == s.want and entry.held == s.held and entry.mode == "n" and extra_ok
end

local function main()
  local bridge = require("rex-bridge")
  local agents = require("rex-bridge.agents")
  local watch = require("rex-bridge.watch")
  local target = require("rex-bridge.target")
  local state = require("rex-bridge.state")
  local screen = require("rex-bridge.screen")
  assert(bridge.setup({ log_level = "debug" }))
  if vim.fn.exists("#RexBridgeStart") == 1 then
    vim.api.nvim_exec_autocmds("VimEnter", { group = "RexBridgeStart", modeline = false })
  end
  result.stream_up = wait(10000, function()
    return (watch.status()) == "up" and agents.scanned()
  end)
  local only = target.choose(agents.list())
  result.target_ok = only ~= nil and only.block_id == stub

  local sample = stub_screen() or ""
  local prompt_line = sample:match("\226\157\175[^\n]*") or ""
  result.screen_sample = prompt_line
  result.screen_nbsp = prompt_line:sub(4, 5) == screen.NBSP
  result.parse = screen.parse(sample)

  vim.cmd.edit(vim.fn.fnameescape(work .. "/src/app.lua"))

  local idle = "osc state=idle:app=claude-code\n"
  run_step({
    name = "insert",
    title = "INSERT: <leader>aa on lines 2-3 -> exactly one bracketed paste of @src/app.lua#2-3, no CR, no Esc",
    ctl = idle .. "mode insert\ndraft \n",
    shows = "-- INSERT --",
    line = 2,
    count = 2,
    key = "aa",
    want = "\27[200~@src/app.lua#2-3 \27[201~",
    held = 0,
  })
  run_step({
    name = "normal",
    title = 'NORMAL: "GA" typed first (two reads), then the paste; nothing else',
    ctl = idle .. "mode normal\ndraft half a thought\n",
    shows = "half a thought",
    line = 1,
    count = 1,
    key = "aa",
    want = "GA\27[200~ @src/app.lua#1 \27[201~",
    held = 0,
  })
  run_step({
    name = "pending",
    title = 'NORMAL with a pending operator (GA cleared the draft): "GA" only, HOLD with the undo hint, no paste',
    ctl = idle .. "mode normal\ndraft keep this draft\ngaclear\n",
    shows = "keep this draft",
    line = 4,
    count = 1,
    key = "aa",
    want = "GA",
    held = 1,
    check = function()
      for _, n in ipairs(notes) do
        if n:find("press u in Claude to undo", 1, true) then
          return true, nil
        end
      end
      return false, "no undo hint in the notes"
    end,
  })
  run_step({
    name = "dialog",
    title = "permission dialog (blocked, permission): HOLD, nothing sent at all",
    ctl = "osc state=blocked:kind=permission:app=claude-code:msg=QWxsb3c/\nmode dialog\n",
    shows = "Do you want to proceed?",
    line = 1,
    count = 2,
    key = "aa",
    want = "",
    held = 1,
    check = function()
      for _, n in ipairs(notes) do
        if n:find("Not sent: api is waiting for your permission", 1, true) then
          return true, nil
        end
      end
      return false, "no hold notice"
    end,
  })
  ---@param pattern string
  ---@return fun(): boolean, string|nil
  local function noted(pattern)
    return function(step_notes)
      for _, n in ipairs(step_notes) do
        if n:find(pattern, 1, true) then
          return true, nil
        end
      end
      return false, "no notice with: " .. pattern
    end
  end
  run_step({
    name = "dialog_idle",
    title = "dialog on screen while the status says idle: the screen parser holds (Rex's real format text), nothing sent",
    ctl = idle .. "mode dialog\n",
    shows = "Do you want to proceed?",
    line = 2,
    count = 1,
    key = "aa",
    want = "",
    held = 1,
    check = noted("Not sent: Claude's prompt isn't showing"),
  })
  run_step({
    name = "transcript",
    title = 'idle, "❯ text" (ASCII space) between two rules above a rule-less dialog: HOLD, no GA, nothing sent',
    ctl = idle .. "mode transcript\n",
    shows = "Do you want to make this edit?",
    line = 3,
    count = 1,
    key = "aa",
    want = "",
    held = 1,
    check = noted("Not sent: Claude's prompt isn't showing"),
  })
  run_step({
    name = "no_bp",
    title = "bracketed paste (2004) off in the stub: HOLD, nothing sent",
    ctl = idle .. "mode insert\ndraft \nbpoff\n",
    shows = "-- INSERT --",
    line = 1,
    count = 1,
    key = "aa",
    want = "",
    held = 1,
    check = noted("Not sent: bracketed paste is off"),
  })
  run_step({
    name = "jump",
    title = "<leader>aA: one paste, then bridge_focus focuses the stub pane",
    ctl = idle .. "mode insert\ndraft \nbpon\n",
    shows = "-- INSERT --",
    line = 3,
    count = 1,
    key = "aA",
    want = "\27[200~@src/app.lua#3 \27[201~",
    held = 0,
    check = function()
      local rex = require("rex-bridge.rex")
      local focused = nil
      local ok = wait(5000, function()
        local done = false
        rex.call("session.view", nil, function(v)
          for _, w in ipairs(type(v) == "table" and v.windows or {}) do
            if w.window_id == v.active_window_id then
              focused = w.focused_block_id
            end
          end
          done = true
        end)
        wait(3000, function()
          return done
        end)
        return focused == stub
      end)
      return ok, ok and nil or ("focused block " .. tostring(focused))
    end,
  })

  -- Fact check (scratch stub only, never through the plugin's send path): a raw
  -- paste event into the stub with 2004 off.
  write_file(ctl, idle .. "mode insert\ndraft fact\nbpoff\n")
  wait(5000, function()
    local text = stub_screen()
    return text ~= nil and text:find("fact", 1, true) ~= nil
  end)
  vim.wait(300)
  local fact_before = #read_file(rec)
  local fact_done = false
  require("rex-bridge.rex").call(
    "block.event",
    { block_id = stub, event = { type = "paste", payload = { text = "a\nb\n" } } },
    function()
      fact_done = true
    end
  )
  wait(3000, function()
    return fact_done
  end)
  vim.wait(500)
  result.unbracketed_got = without_focus_reports(read_file(rec):sub(fact_before + 1))

  local locks = state.path("locks")
  local n = 0
  for _ in vim.fs.dir(locks or "") do
    n = n + 1
  end
  result.locks_left = n
  finish(0)
end

local ok, err = pcall(main)
if not ok then
  result.error = tostring(err)
  finish(2)
end
