-- lua/rex-bridge/send.lua: the send pipeline against a fake Rex that models a
-- fullscreen Claude: paste via block.event, the GA path (Claude in vim NORMAL mode
-- first gets "GA", which moves to the end of the draft and enters INSERT, because a
-- paste in NORMAL loses its first character), holds, the cross-process lock, single
-- flight, <leader>aA jump, and that nothing but "GA" and the paste ever reaches
-- Claude (no Esc, no CR).

local h = dofile("tests/helpers.lua")
local agents = require("rex-bridge.agents")
local guard = require("rex-bridge.guard")
local picker = require("rex-bridge.picker")
local rex = require("rex-bridge.rex")
local send = require("rex-bridge.send")
local state = require("rex-bridge.state")
local target = require("rex-bridge.target")

local OWN = "block:01a25264-6aa0-7c25-ba6b-0bf53551e402"
local API = "block:01a25264-6cf9-757e-ad65-56b1aadf1d66"
local TESTS = "block:01a25264-7597-731c-a62e-9fdb85c9df89"
local NBSP = "\194\160"

---@class FakeClaude
---@field cwd string
---@field state string
---@field kind? string
---@field mode "insert"|"normal"|"dialog"
---@field draft string
---@field draft_after_ga? string   a pending operator: GA changes the draft
---@field bp boolean               bracketed paste on
---@field bp_seq? boolean[]        2004 for the next modes reads, in order (then bp)

---@param c FakeClaude
---@return string
local function screen_of(c)
  local r = string.rep("─", 50)
  if c.mode == "dialog" then
    return table.concat({
      "> conversation",
      r,
      " Bash command",
      "   rm -rf build",
      " Do you want to proceed?",
      " ❯ 1. Yes",
      "   2. No",
      r,
      "",
    }, "\n")
  end
  local label = c.mode == "insert" and "-- INSERT -- " or ""
  return table.concat({
    "> conversation",
    string.rep("─", 30) .. " api ───",
    "❯" .. NBSP .. c.draft,
    r,
    "",
    "  " .. label .. "⏵⏵ auto mode on · 1 background task",
    "",
    "  ◯ progress",
  }, "\n")
end

describe("send pipeline with a fake Claude", function()
  local fake, notes, restore_notify, dir, claude, view_json, claudes_by_block

  ---@param block string
  ---@param c FakeClaude|nil
  ---@param method string
  ---@return table|nil
  local function reply_for(block, c, method)
    if c == nil then
      if method == "process" then
        return { foreground = { pid = 10, name = "zsh", argv0 = "-zsh", path = "/bin/zsh", cwd = dir } }
      end
      if method == "program_status" then
        return { records = {} }
      end
      return nil
    end
    local pid = block == API and 500 or 600
    local fg =
      { pid = pid, name = "2.1.337", argv0 = "claude", path = "/u/.local/share/claude/versions/2.1.337", cwd = c.cwd }
    if method == "process" then
      return { foreground = fg }
    end
    if method == "program_status" then
      return {
        records = {
          {
            state = c.state,
            kind = c.kind,
            app = "claude-code",
            effective_app = "claude-code",
            owner = { pid = pid, name = "2.1.337" },
          },
        },
      }
    end
    if method == "modes" then
      local bp = c.bp
      if c.bp_seq ~= nil and #c.bp_seq > 0 then
        bp = table.remove(c.bp_seq, 1)
      end
      return {
        screen = "alternate",
        modes = {
          { name = "bracketed_paste", number = 2004, set = bp },
          { name = "synchronized_output", number = 2026, set = false },
        },
      }
    end
    if method == "format" then
      return { content = screen_of(c) }
    end
    if method == "write" then
      return vim.empty_dict()
    end
    return nil
  end

  local on_format -- optional hook, run at each format call (a takeover, ...)
  local event_reply -- optional process result for block.event (a failed paste)
  local ga_reply -- optional process result for the "GA" write (a failed write)

  before_each(function()
    on_format = nil
    event_reply = nil
    ga_reply = nil
    dir = vim.uv.fs_realpath(h.scratch_dir("send"))
    claude = { cwd = dir, state = "idle", mode = "insert", draft = "", bp = true }
    claudes_by_block = { [API] = claude }
    view_json = h.fixture("view_rev31.json")
    local runner
    runner, fake = h.fake_rex(function(call)
      if call.method == "session.view" then
        return { code = 0, stdout = view_json }
      end
      if call.method == "block.event" then
        return event_reply or { code = 0, stdout = "{}" }
      end
      if call.kind == "do" then
        return { code = 0, stdout = vim.json.encode({ action = "focused", block_id = call.payload.block }) }
      end
      if call.block_method ~= nil then
        local c = claudes_by_block[call.block_id]
        if call.block_method == "format" and on_format ~= nil then
          on_format()
        end
        if call.block_method == "write" and ga_reply ~= nil then
          return ga_reply
        end
        if call.block_method == "write" and c ~= nil and call.payload.args.data == "GA" and c.mode == "normal" then
          c.mode = "insert"
          if c.draft_after_ga ~= nil then
            c.draft = c.draft_after_ga
          end
        end
        local value = reply_for(call.block_id, c, call.block_method)
        if value == nil then
          return { code = 3, stderr = "Error: block not found (status=404 code=not_found)\n" }
        end
        return { code = 0, stdout = vim.json.encode(value) }
      end
      return nil
    end)
    assert.is_true(rex.configure({ bin = "/fake/rex", block = OWN, runner = runner }))
    agents.configure(OWN)
    target.configure(OWN)
    target.clear("test setup")
    send.reset()
    send.configure({ ref_style = "at_range", lock_stale_ms = 5000, log_level = "info", keymaps = true })
    h.write(dir .. "/settings.json", vim.json.encode({ editorMode = "vim", tui = "fullscreen" }))
    guard._set_settings_paths({ settings = dir .. "/settings.json", global = dir .. "/none.json" })
    notes, restore_notify = h.capture_notify()
  end)

  after_each(function()
    restore_notify()
    pcall(vim.keymap.del, "x", "<F12>")
    pcall(vim.keymap.del, "x", "<F11>")
    picker.close()
    guard._set_settings_paths(nil)
    send.reset()
    target.clear("test teardown")
    target.reset()
    agents.reset()
    rex.reset()
    vim.cmd("silent! %bwipeout!")
  end)

  ---@return FakeRexCall[]
  local function events()
    return vim.tbl_filter(function(c)
      return c.method == "block.event"
    end, fake.calls)
  end

  ---@return FakeRexCall[]
  local function writes()
    return vim.tbl_filter(function(c)
      return c.block_method == "write"
    end, fake.calls)
  end

  ---@param pattern string
  ---@return boolean
  local function noted(pattern)
    for _, n in ipairs(notes) do
      if n.msg:find(pattern) then
        return true
      end
    end
    return false
  end

  ---Nothing but "GA" was written; no paste holds Esc or CR, and none ends with a
  ---line break (Rex turns LF into Enter when 2004 is off at delivery).
  local function assert_no_esc_no_cr()
    for _, w in ipairs(writes()) do
      assert.are.equal("GA", w.payload.args.data)
    end
    for _, e in ipairs(events()) do
      assert.are.equal("paste", e.payload.event.type)
      local text = e.payload.event.payload.text
      assert.is_nil(text:find("[\27\r]"), vim.inspect(text))
      assert.is_nil(text:find("\n$"), vim.inspect(text))
      assert.is_nil(e.payload.session_id)
    end
  end

  ---Open a file under Claude's cwd and send lines a..b with the real x-mode entry point.
  ---@param a integer
  ---@param b integer
  ---@param opts? { jump: boolean }
  local function send_lines(a, b, opts)
    vim.keymap.set("x", "<F12>", send.key_send(opts or { jump = false }))
    local keys = ("%dGV%s<F12>"):format(a, b > a and ((b - a) .. "j") or "")
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "x", false)
  end

  local function open_file()
    assert(vim.fn.mkdir(dir .. "/src", "p") == 1)
    h.write(dir .. "/src/x.lua", "one\ntwo\nthree\nfour\n")
    vim.cmd.edit(vim.fn.fnameescape(dir .. "/src/x.lua"))
  end

  local function idle()
    local queued, busy = send.pending()
    return queued == 0 and not busy
  end

  ---@return string
  local function lock_file()
    return assert(state.path("locks", (assert(state.block_uuid(API)))))
  end

  it("a selection in INSERT: exactly one bracketed paste of @rel#a-b, no write, lock released", function()
    open_file()
    send_lines(2, 3)
    assert.is_true(
      h.wait_for(function()
        return #events() == 1 and idle()
      end, 3000),
      vim.inspect(notes)
    )
    assert.are.equal("@src/x.lua#2-3 ", events()[1].payload.event.payload.text)
    assert.are.equal(API, events()[1].payload.block_id)
    assert.are.equal(0, #writes())
    assert.is_true(noted("Draft in api, Enter not pressed"))
    assert.is_true(noted("Sending to api %(only Claude in this tab%)"))
    assert.is_nil(vim.uv.fs_stat(lock_file()))
    assert_no_esc_no_cr()
  end)

  it("Claude in vim NORMAL: types GA first, sees INSERT with the same draft, then pastes", function()
    claude.mode = "normal"
    claude.draft = "half a thought"
    open_file()
    send_lines(1, 1)
    assert.is_true(
      h.wait_for(function()
        return #events() == 1 and idle()
      end, 3000),
      vim.inspect(notes)
    )
    local w, e = nil, nil
    for i, c in ipairs(fake.calls) do
      if c.block_method == "write" then
        w = w or i
      elseif c.method == "block.event" then
        e = i
      end
    end
    assert.are.equal(1, #writes())
    assert.is_true(w < e, "GA before the paste")
    -- The draft is not empty: one space before the item, never a line break.
    assert.are.equal(" @src/x.lua#1 ", events()[1].payload.event.payload.text)
    assert_no_esc_no_cr()
  end)

  it("NORMAL with a pending operator (GA changed the draft): hold with the undo hint, no paste", function()
    claude.mode = "normal"
    claude.draft = "keep me"
    claude.draft_after_ga = ""
    open_file()
    send_lines(1, 2)
    assert.is_true(
      h.wait_for(function()
        return idle() and #send.held() == 1
      end, 3000),
      vim.inspect(notes)
    )
    assert.are.equal(1, #writes())
    assert.are.equal(0, #events())
    assert.is_true(noted("press u in Claude to undo"))
    assert.is_true(noted("GA was typed there, nothing pasted"))
    assert.is_nil(vim.uv.fs_stat(lock_file()))
    assert_no_esc_no_cr()
  end)

  it("a permission dialog (blocked): HOLD, nothing typed, text kept; retry delivers it later", function()
    claude.state = "blocked"
    claude.kind = "permission"
    claude.mode = "dialog"
    open_file()
    send_lines(2, 2)
    assert.is_true(
      h.wait_for(function()
        return idle() and #send.held() == 1
      end, 3000),
      vim.inspect(notes)
    )
    assert.are.equal(0, #writes())
    assert.are.equal(0, #events())
    assert.is_true(noted("Not sent: api is waiting for your permission"))
    assert.is_true(noted("nothing was typed in that pane"))
    assert.are.equal("api is waiting for your permission", send.held()[1].reason)
    -- The user answers Claude; :RexBridge retry sends the held text through the guard.
    claude.state = "idle"
    claude.kind = nil
    claude.mode = "insert"
    send.retry()
    assert.is_true(
      h.wait_for(function()
        return #events() == 1 and idle()
      end, 3000),
      vim.inspect(notes)
    )
    assert.are.equal("@src/x.lua#2 ", events()[1].payload.event.payload.text)
    assert.are.equal(0, #send.held())
    assert_no_esc_no_cr()
  end)

  it("idle but a dialog on screen (no prompt box): HOLD, nothing typed", function()
    claude.mode = "dialog"
    open_file()
    send_lines(1, 1)
    assert.is_true(h.wait_for(function()
      return idle() and #send.held() == 1
    end, 3000))
    assert.are.equal(0, #writes() + #events())
    assert.is_true(noted("Claude's prompt isn't showing"))
  end)

  it("bracketed paste off: HOLD, nothing typed", function()
    claude.bp = false
    open_file()
    send_lines(1, 1)
    assert.is_true(h.wait_for(function()
      return idle() and #send.held() == 1
    end, 3000))
    assert.are.equal(0, #writes() + #events())
    assert.is_true(noted("bracketed paste is off"))
  end)

  it("2004 goes off between the guard and the paste: HOLD, no paste event", function()
    claude.bp_seq = { true, false } -- the guard's read, then the re-read before the paste
    open_file()
    send_lines(1, 1)
    assert.is_true(
      h.wait_for(function()
        return idle() and #send.held() == 1
      end, 3000),
      vim.inspect(notes)
    )
    assert.are.equal(0, #events() + #writes())
    assert.is_true(noted("bracketed paste went off just before the paste"))
    local modes_reads = 0
    for _, c in ipairs(fake.calls) do
      if c.block_method == "modes" then
        modes_reads = modes_reads + 1
      end
    end
    assert.are.equal(2, modes_reads)
  end)

  it("another Neovim takes the lock over during the guard: no GA, no paste, HOLD", function()
    claude.mode = "normal"
    claude.draft = "d"
    on_format = function()
      h.write(lock_file(), "12345:67") -- removed ours as stale and took it
    end
    open_file()
    send_lines(1, 1)
    assert.is_true(
      h.wait_for(function()
        return idle() and #send.held() == 1
      end, 3000),
      vim.inspect(notes)
    )
    assert.are.equal(0, #writes() + #events())
    assert.is_true(noted("another Neovim took over the send lock"))
    assert.are.equal("12345:67", h.read(lock_file())) -- theirs, left alone
    os.remove(lock_file())
  end)

  it("the lock is taken over between the guard and the paste (INSERT): no paste, HOLD", function()
    local formats = 0
    on_format = function()
      formats = formats + 1
      h.write(lock_file(), "12345:67")
    end
    open_file()
    send_lines(1, 1)
    assert.is_true(
      h.wait_for(function()
        return idle() and #send.held() == 1
      end, 3000),
      vim.inspect(notes)
    )
    assert.are.equal(1, formats)
    assert.are.equal(0, #writes() + #events())
    assert.is_true(noted("another Neovim took over the send lock"))
    os.remove(lock_file())
  end)

  it("a long guard refreshes the lock at every round, so it never looks stale", function()
    claude.mode = "normal"
    claude.draft = "d"
    local ages = {}
    on_format = function()
      local st = vim.uv.fs_stat(lock_file())
      if st ~= nil then
        table.insert(ages, state.now_ms() - (st.mtime.sec * 1000 + st.mtime.nsec / 1e6))
      end
      -- Age it as if each round took 6 s; the next round must touch it again.
      local t = (state.now_ms() - 6000) / 1000
      vim.uv.fs_utime(lock_file(), t, t)
    end
    open_file()
    send_lines(1, 1)
    assert.is_true(
      h.wait_for(function()
        return #events() == 1 and idle()
      end, 3000),
      vim.inspect(notes)
    )
    assert.is_true(#ages >= 3, vim.inspect(ages)) -- 2 guard rounds + at least 1 GA poll
    for _, age in ipairs(ages) do
      assert.is_true(age < 1000, vim.inspect(ages))
    end
  end)

  it("<leader>aA: pastes, then jumps with bridge_focus block=<target>", function()
    open_file()
    send_lines(3, 4, { jump = true })
    assert.is_true(
      h.wait_for(function()
        for _, c in ipairs(fake.calls) do
          if c.kind == "do" and c.action == "bridge_focus" then
            return true
          end
        end
        return false
      end, 3000),
      vim.inspect(notes)
    )
    local e, f = nil, nil
    for i, c in ipairs(fake.calls) do
      if c.method == "block.event" then
        e = i
      elseif c.kind == "do" then
        f = i
        assert.are.same({ block = API }, c.payload)
      end
    end
    assert.is_true(e < f, "jump after the paste")
  end)

  it("waits while another Neovim holds the lock, then sends", function()
    open_file()
    assert(vim.fn.mkdir(vim.fs.dirname(lock_file()), "p") == 1)
    h.write(lock_file(), "99999:1")
    send_lines(1, 1)
    vim.wait(400)
    assert.are.equal(0, #events())
    os.remove(lock_file())
    assert.is_true(h.wait_for(function()
      return #events() == 1 and idle()
    end, 3000))
    assert.is_nil(vim.uv.fs_stat(lock_file()))
  end)

  it("one send at a time: a second key while the first runs is queued and goes after it", function()
    open_file()
    vim.keymap.set("x", "<F11>", send.key_text())
    send_lines(1, 1)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("4GV<F11>", true, false, true), "x", false)
    assert.is_true(
      h.wait_for(function()
        return #events() == 2 and idle()
      end, 4000),
      vim.inspect(notes)
    )
    assert.are.equal("@src/x.lua#1 ", events()[1].payload.event.payload.text)
    assert.are.equal("src/x.lua:4\n```lua\nfour\n``` ", events()[2].payload.event.payload.text)
    -- The second guard round started after the first paste.
    local first_event, second_round = nil, nil
    for i, c in ipairs(fake.calls) do
      if c.method == "block.event" and first_event == nil then
        first_event = i
      elseif first_event ~= nil and c.block_method == "modes" and second_round == nil then
        second_round = i
      end
    end
    assert.is_true(second_round ~= nil and second_round > first_event)
    assert_no_esc_no_cr()
  end)

  it("normal <leader>aa sends a file ref; a modified buffer is written first", function()
    open_file()
    vim.api.nvim_buf_set_lines(0, 0, 1, false, { "ONE" })
    send.key_send({ jump = false })()
    assert.is_true(
      h.wait_for(function()
        return #events() == 1 and idle()
      end, 3000),
      vim.inspect(notes)
    )
    assert.are.equal("@src/x.lua ", events()[1].payload.event.payload.text)
    assert.are.equal("ONE\ntwo\nthree\nfour\n", h.read(dir .. "/src/x.lua"))
  end)

  it("two Claudes and no target: the picker opens; closing it keeps the text", function()
    claudes_by_block[TESTS] = { cwd = dir, state = "idle", mode = "insert", draft = "", bp = true }
    local view = vim.json.decode(view_json)
    -- Move api out of our tab, into its own window: no Claude in this tab, two in the session.
    local api_block = table.remove(view.windows[1].layers[1].blocks, 2)
    table.insert(view.windows, {
      window_id = "window:3",
      focused_block_id = API,
      layers = { { layer_id = "layer:3", kind = "tiled", blocks = { api_block } } },
    })
    view_json = vim.json.encode(view)
    open_file()
    send_lines(1, 1)
    assert.is_true(h.wait_for(picker.is_open, 3000), vim.inspect(notes))
    vim.api.nvim_feedkeys("q", "x", false)
    assert.is_true(h.wait_for(function()
      return idle() and #send.held() == 1
    end, 3000))
    assert.are.equal("no Claude was chosen", send.held()[1].reason)
    assert.are.equal(0, #writes() + #events())
  end)

  ---@return boolean
  local function held_one()
    return idle() and #send.held() == 1
  end

  it("a paste killed mid-way (exit 130): may have reached Claude; retry warns first, then sends", function()
    event_reply = { code = 130, stderr = "Error: interrupted\n" }
    open_file()
    send_lines(2, 2)
    assert.is_true(h.wait_for(held_one, 3000), vim.inspect(notes))
    assert.are.equal(1, #events())
    assert.is_true(send.held()[1].unsure)
    assert.is_true(noted("^rex%-bridge: Maybe sent: the paste failed %(exit_130%)"))
    assert.is_true(noted("the paste may have reached api"))
    assert.is_true(noted("check that pane before :RexBridge retry"))
    assert.is_false(noted("nothing was typed in that pane"))
    -- The first retry only warns and sends nothing.
    event_reply = nil
    send.retry()
    assert.is_true(noted("1 held item%(s%) may already be in Claude's prompt"))
    vim.wait(200)
    assert.are.equal(1, #events())
    assert.are.equal(1, #send.held())
    assert.is_false(send.held()[1].unsure)
    -- The second retry sends.
    send.retry()
    assert.is_true(
      h.wait_for(function()
        return #events() == 2 and idle()
      end, 3000),
      vim.inspect(notes)
    )
    assert.are.equal(0, #send.held())
    assert_no_esc_no_cr()
  end)

  it("a paste killed by a signal after GA: says GA was typed and the paste may have arrived", function()
    claude.mode = "normal"
    claude.draft = "d"
    event_reply = { code = 0, signal = 9 }
    open_file()
    send_lines(1, 1)
    assert.is_true(h.wait_for(held_one, 3000), vim.inspect(notes))
    assert.is_true(send.held()[1].unsure)
    assert.is_true(noted("%(signal_9%)"))
    assert.is_true(noted("GA was typed there and the paste may have reached api"))
  end)

  it("a paste that definitely failed (server error): nothing typed, retry sends at once", function()
    event_reply = { code = 3, stderr = "Error: block not found (status=404 code=not_found)\n" }
    open_file()
    send_lines(2, 2)
    assert.is_true(h.wait_for(held_one, 3000), vim.inspect(notes))
    assert.is_false(send.held()[1].unsure)
    assert.is_true(noted("^rex%-bridge: Not sent: the paste failed %(not_found%)"))
    assert.is_true(noted("nothing was typed in that pane"))
    assert.is_false(noted("may have reached"))
    event_reply = nil
    send.retry()
    assert.is_true(
      h.wait_for(function()
        return #events() == 2 and idle()
      end, 3000),
      vim.inspect(notes)
    )
    assert.are.equal(0, #send.held())
  end)

  it("typing GA killed mid-way: GA may have been typed; no paste; retry warns first", function()
    claude.mode = "normal"
    claude.draft = "d"
    ga_reply = { code = 130, stderr = "Error: interrupted\n" }
    open_file()
    send_lines(1, 1)
    assert.is_true(h.wait_for(held_one, 3000), vim.inspect(notes))
    assert.are.equal(1, #writes())
    assert.are.equal(0, #events())
    assert.is_true(send.held()[1].unsure)
    assert.is_true(noted("Maybe sent: cannot type GA %(exit_130%)"))
    assert.is_true(noted("GA may have been typed there, nothing pasted"))
    send.retry()
    assert.is_true(noted("may already be in Claude's prompt"))
    assert.are.equal(1, #send.held())
  end)

  it("typing GA definitely failed: nothing typed, not marked unsure", function()
    claude.mode = "normal"
    claude.draft = "d"
    ga_reply = { code = 3, stderr = "Error: block not found (status=404 code=not_found)\n" }
    open_file()
    send_lines(1, 1)
    assert.is_true(h.wait_for(held_one, 3000), vim.inspect(notes))
    assert.is_false(send.held()[1].unsure)
    assert.is_true(noted("Not sent: cannot type GA %(not_found%)"))
    assert.is_true(noted("nothing was typed in that pane"))
  end)

  it("reset() during a send: the old send types nothing, holds nothing, and does not end the new one", function()
    local formats = 0
    on_format = function()
      formats = formats + 1
      if formats == 1 then
        send.reset()
        send.enqueue({ parts = { { text = "@after-reset\n" } }, jump = false, src = "after reset" })
      end
    end
    -- After the old job releases its lock, the new job must still count as busy.
    local busy_after_old_finish = nil
    local real_release = state.lock_release
    state.lock_release = function(name)
      local ok, err = real_release(name)
      if busy_after_old_finish == nil then
        vim.schedule(function()
          local _, busy = send.pending()
          busy_after_old_finish = busy
        end)
      end
      return ok, err
    end
    open_file()
    send_lines(1, 1)
    local done = h.wait_for(function()
      return #events() == 1 and idle()
    end, 4000)
    state.lock_release = real_release
    assert.is_true(done, vim.inspect(notes))
    assert.are.equal("@after-reset ", events()[1].payload.event.payload.text)
    assert.are.equal(0, #send.held())
    assert.are.equal(0, #writes())
    assert.is_true(busy_after_old_finish)
    assert.is_false(noted("Not sent"))
    assert.is_nil(vim.uv.fs_stat(lock_file()))
  end)

  it("check (dry run) reports the decision and types nothing", function()
    claude.mode = "normal"
    local got = nil
    send.check(function(d)
      got = d
    end)
    assert.is_true(h.wait_for(function()
      return got ~= nil
    end, 3000))
    assert.are.equal("ga", got.verdict)
    assert.are.equal(0, #writes() + #events())
    assert.is_true(noted("nothing was typed"))
  end)
end)

describe("send.is_ambiguous_error", function()
  it("treats a timeout, a signal, exit 130 and an unreadable reply as maybe delivered", function()
    for _, code in ipairs({ "timeout", "signal_9", "signal_15", "exit_130", "bad_json" }) do
      assert.is_true(send.is_ambiguous_error({ code = code, msg = "" }), code)
    end
    for _, code in ipairs({ "exit_1", "exit_2", "not_found", "target_gone", "spawn_failed", "not_configured" }) do
      assert.is_false(send.is_ambiguous_error({ code = code, msg = "" }), code)
    end
  end)
end)

describe("send payload text", function()
  it("render_parts joins items with one line break and ends with exactly one", function()
    assert.are.equal("@a#1\n@b#2\n", send.render_parts({ { text = "@a#1\n" }, { text = "@b#2\n\n" } }, "/w"))
  end)

  it("paste_text: no final line break; a space after the item, and before it when the draft is not empty", function()
    assert.are.equal("@a#1 ", send.paste_text("@a#1\n", ""))
    assert.are.equal("@a#1 ", send.paste_text("@a#1\n", nil))
    assert.are.equal(" @a#1 ", send.paste_text("@a#1\n", "half a thought"))
    assert.are.equal("@a#1\n@b#2 ", send.paste_text("@a#1\n@b#2\n", ""))
    assert.are.equal("x.lua:1\n```lua\nx\n``` ", send.paste_text("x.lua:1\n```lua\nx\n```\n", ""))
    -- A one-item ref has no line break at all: even an unbracketed delivery cannot submit.
    assert.is_nil(send.paste_text("@src/app.lua#2-3\n", "draft"):find("[\r\n]"))
  end)
end)
