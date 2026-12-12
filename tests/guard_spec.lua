-- lua/rex-bridge/guard.lua: the pre-send decision table,
-- Claude settings, and the async rounds (2026 re-reads, two-read NORMAL rule, tail
-- read with the format id) against a fake Rex.

local h = dofile("tests/helpers.lua")
local guard = require("rex-bridge.guard")
local rex = require("rex-bridge.rex")

local OWN = "block:01a25264-6aa0-7c25-ba6b-0bf53551e402"
local API = "block:01a25264-6cf9-757e-ad65-56b1aadf1d66"
local NBSP = "\194\160"

---@type RexBridgeTarget
local T = { block_id = API, pid = 100, proc_name = "2.1.337", label = "api", cwd = "/w", how = "auto", chosen_at = 1 }
local FG = { pid = 100, name = "2.1.337", argv0 = "claude", path = "/u/.local/share/claude/versions/2.1.337" }

---@param s string
---@return table
local function status(s, kind, owner)
  return {
    records = {
      {
        state = s,
        kind = kind,
        app = "claude-code",
        effective_app = "claude-code",
        owner = owner or { pid = 100, name = "2.1.337" },
      },
      { id = "bg1", state = "working", effective_app = "claude-code", owner = { pid = 100, name = "2.1.337" } },
    },
  }
end

---@param o { screen?: string, bp?: boolean|nil, sync?: boolean, no_bp?: boolean, ansi_bp?: boolean }|nil
---@return table
local function modes(o)
  o = o or {}
  local list = {
    { name = "insert", number = 4, ansi = true, set = o.ansi_bp == true },
  }
  if o.ansi_bp then
    table.insert(list, { name = "fake_ansi_2004", number = 2004, ansi = true, set = true })
  end
  if not o.no_bp then
    table.insert(list, { name = "bracketed_paste", number = 2004, set = o.bp ~= false })
  end
  table.insert(list, { name = "synchronized_output", number = 2026, set = o.sync == true })
  return { screen = o.screen or "alternate", modes = list }
end

---@param footer_label string|nil  "-- INSERT --", nil for NORMAL
---@param draft string|nil
---@return string
local function screen_text(footer_label, draft)
  local r = string.rep("─", 40)
  return table.concat({
    "> conversation",
    string.rep("─", 30) .. " api ─",
    "❯" .. NBSP .. (draft or "draft"),
    r,
    "",
    "  " .. (footer_label or "") .. " ⏵⏵ auto mode on",
    "",
  }, "\n")
end

---@param o table|nil  overrides
---@return RexBridgeGuardSnapshot
local function snap(o)
  local s = { proc = { foreground = FG }, status = status("idle"), modes = modes(), text = screen_text("-- INSERT --") }
  for k, v in pairs(o or {}) do
    s[k] = v
  end
  return s
end

---@param o table|nil
---@return RexBridgeGuardCtx
local function ctx(o)
  local c = { target = T, settings = { editor_mode = "vim", tui = "fullscreen" }, sync_reads = 0, normal_seen = false }
  for k, v in pairs(o or {}) do
    c[k] = v
  end
  return c
end

describe("guard.decide", function()
  it("everything fine, footer INSERT: send", function()
    local d = guard.decide(snap(), ctx())
    assert.are.equal("send", d.verdict)
    assert.are.equal("insert", d.parse.mode)
    assert.is_falsy(d.refresh_target)
  end)

  it("idle, working, done and error all allow a send", function()
    for _, s in ipairs({ "idle", "working", "done", "error" }) do
      assert.are.equal("send", guard.decide(snap({ status = status(s) }), ctx()).verdict, s)
    end
  end)

  it("a failed read: gone (not_found, target_gone) clears the target; anything else holds", function()
    for _, code in ipairs({ "not_found", "target_gone" }) do
      local d = guard.decide({ err = { code = code, msg = "x" } }, ctx())
      assert.are.equal("hold", d.verdict)
      assert.are.equal("gone", d.code)
      assert.is_true(d.clear_target)
      assert.matches("api pane is gone", d.reason)
    end
    local d = guard.decide({ err = { code = "timeout", msg = "slow" } }, ctx())
    assert.are.equal("hold", d.verdict)
    assert.are.equal("read_failed", d.code)
    assert.is_falsy(d.clear_target)
  end)

  it("foreground is not Claude: hold, clear the target", function()
    local d = guard.decide(snap({ proc = { foreground = { pid = 5, name = "zsh", argv0 = "-zsh" } } }), ctx())
    assert.are.equal("hold", d.verdict)
    assert.are.equal("not_claude", d.code)
    assert.is_true(d.clear_target)
    assert.are.equal("Claude is not running in that pane", d.reason)
  end)

  it("a new Claude pid in the same pane: refresh the target, still send", function()
    local fg = vim.tbl_extend("force", FG, { pid = 222 })
    local d = guard.decide(
      snap({ proc = { foreground = fg }, status = status("idle", nil, { pid = 222, name = "2.1.337" }) }),
      ctx()
    )
    assert.are.equal("send", d.verdict)
    assert.is_true(d.refresh_target)
  end)

  it("no root claude-code record, owner mismatch, missing owner, child only: Claude's state can't be read", function()
    local cases = {
      { records = {} },
      status("idle", nil, { pid = 999, name = "2.1.337" }),
      status("idle", nil, { pid = 100, name = "zsh" }),
      { records = { { state = "idle", app = "claude-code", effective_app = "claude-code" } } },
      {
        records = {
          { id = "bg1", state = "idle", effective_app = "claude-code", owner = { pid = 100, name = "2.1.337" } },
        },
      },
      {
        records = {
          { state = "idle", app = "cargo", effective_app = "cargo", owner = { pid = 100, name = "2.1.337" } },
        },
      },
    }
    for i, st in ipairs(cases) do
      local d = guard.decide(snap({ status = st }), ctx())
      assert.are.equal("hold", d.verdict, i)
      assert.are.equal("no_status", d.code, i)
      assert.are.equal("Claude's state can't be read", d.reason, i)
    end
  end)

  it('blocked: hold "api is waiting for your <kind>"; an unknown state holds too', function()
    local d = guard.decide(snap({ status = status("blocked", "permission") }), ctx())
    assert.are.equal("hold", d.verdict)
    assert.are.equal("blocked", d.code)
    assert.are.equal("api is waiting for your permission", d.reason)
    assert.are.equal("api is waiting for your answer", guard.decide(snap({ status = status("blocked") }), ctx()).reason)
    local u = guard.decide(snap({ status = status("thinking") }), ctx())
    assert.are.equal("hold", u.verdict)
    assert.are.equal("state", u.code)
  end)

  it("screen row follows Claude's tui setting", function()
    assert.are.equal("screen", guard.decide(snap({ modes = modes({ screen = "primary" }) }), ctx()).code)
    local default = ctx({ settings = { editor_mode = "vim", tui = "default" } })
    assert.are.equal("screen", guard.decide(snap(), default).code)
    assert.are.equal("send", guard.decide(snap({ modes = modes({ screen = "primary" }) }), default).verdict)
    -- An unknown value counts as primary (Rex docs).
    assert.are.equal("screen", guard.decide(snap({ modes = modes({ screen = "weird" }) }), ctx()).code)
    -- tui unknown: the screen row is skipped, the parser still needs the box.
    local unknown = ctx({ settings = { editor_mode = "vim", tui = "unknown" } })
    assert.are.equal("send", guard.decide(snap({ modes = modes({ screen = "primary" }) }), unknown).verdict)
  end)

  it("bracketed paste: set:false (listed but off), missing, or only an ANSI 2004: hold", function()
    for i, m in ipairs({
      modes({ bp = false }),
      modes({ no_bp = true }),
      modes({ no_bp = true, ansi_bp = true }),
      { screen = "alternate" },
    }) do
      local d = guard.decide(snap({ modes = m }), ctx())
      assert.are.equal("hold", d.verdict, i)
      assert.are.equal("no_bracketed_paste", d.code, i)
    end
  end)

  it("DEC 2026 set: retry up to 3 times, then hold; set:false is no retry", function()
    local m = modes({ sync = true })
    assert.are.equal("retry", guard.decide(snap({ modes = m }), ctx({ sync_reads = 0 })).verdict)
    assert.are.equal("retry", guard.decide(snap({ modes = m }), ctx({ sync_reads = 2 })).verdict)
    local d = guard.decide(snap({ modes = m }), ctx({ sync_reads = 3 }))
    assert.are.equal("hold", d.verdict)
    assert.are.equal("sync_hold", d.code)
    assert.are.equal("send", guard.decide(snap({ modes = modes({ sync = false }) }), ctx()).verdict)
  end)

  it("NORMAL needs two reads in a row: first recheck, then GA", function()
    local s = snap({ text = screen_text(nil, "my draft") })
    local first = guard.decide(s, ctx({ normal_seen = false }))
    assert.are.equal("recheck", first.verdict)
    local second = guard.decide(s, ctx({ normal_seen = true }))
    assert.are.equal("ga", second.verdict)
    assert.are.equal("my draft", second.parse.draft)
  end)

  it("editor mode not vim: no mode check and never GA; unknown editor holds on a label-less footer", function()
    local s = snap({ text = screen_text(nil) })
    assert.are.equal(
      "send",
      guard.decide(s, ctx({ settings = { editor_mode = "normal", tui = "fullscreen" } })).verdict
    )
    local d = guard.decide(s, ctx({ settings = { editor_mode = "unknown", tui = "fullscreen" } }))
    assert.are.equal("hold", d.verdict)
    assert.are.equal("editor_unknown", d.code)
    assert.are.equal(
      "send",
      guard.decide(snap(), ctx({ settings = { editor_mode = "unknown", tui = "unknown" } })).verdict
    )
  end)

  it("VISUAL, a dialog, no prompt box, a too-tall footer: hold \"Claude's prompt isn't showing\"", function()
    local texts = {
      screen_text("-- VISUAL --"),
      table.concat({ string.rep("─", 40), " Do you want to proceed?", " ❯ 1. Yes", string.rep("─", 40) }, "\n"),
      "no box here",
      screen_text("-- INSERT --") .. string.rep("\nline", 13),
    }
    for i, text in ipairs(texts) do
      local d = guard.decide(snap({ text = text }), ctx())
      assert.are.equal("hold", d.verdict, i)
      assert.are.equal("prompt", d.code, i)
      assert.is_truthy(d.reason:find("^Claude's prompt isn't showing"), i)
    end
  end)
end)

describe("guard.after_ga", function()
  local insert = { verdict = "send", code = "ok", parse = { mode = "insert", draft = "my draft" } }

  it("INSERT with the same draft: send", function()
    assert.are.equal("send", guard.after_ga(insert, "my draft", "api").verdict)
  end)

  it("INSERT with another draft (a pending operator ate it): hold with the undo hint", function()
    local d = guard.after_ga(insert, "other", "api")
    assert.are.equal("hold", d.verdict)
    assert.are.equal("draft_changed", d.code)
    assert.are.equal("api's draft changed when I moved to its end: press u in Claude to undo", d.reason)
  end)

  it("still NORMAL, recheck or a 2026 frame: keep polling (nil); a hold stays a hold", function()
    assert.is_nil(guard.after_ga({ verdict = "ga", code = "normal" }, "x", "api"))
    assert.is_nil(guard.after_ga({ verdict = "recheck", code = "normal_once" }, "x", "api"))
    assert.is_nil(guard.after_ga({ verdict = "retry", code = "sync" }, "x", "api"))
    local hold = { verdict = "hold", code = "blocked", reason = "r" }
    assert.are.equal(hold, guard.after_ga(hold, "x", "api"))
  end)

  it("a hold after GA whose parse shows a changed draft: draft_changed (the undo hint wins)", function()
    local visual = {
      verdict = "hold",
      code = "prompt",
      reason = "Claude's prompt isn't showing (VISUAL)",
      parse = { mode = "visual", label = "VISUAL", draft = "" },
    }
    local d = guard.after_ga(visual, "keep me", "api")
    assert.are.equal("draft_changed", d.code)
    assert.matches("press u in Claude to undo", d.reason)
    -- Same draft, or no draft in the parse (e.g. blocked: decide() never parsed): the hold stays.
    local same = {
      verdict = "hold",
      code = "prompt",
      reason = "r",
      parse = { mode = "visual", label = "VISUAL", draft = "keep me" },
    }
    assert.are.equal(same, guard.after_ga(same, "keep me", "api"))
    local dialog = { verdict = "hold", code = "prompt", reason = "r", parse = { mode = "dialog", reason = "x" } }
    assert.are.equal(dialog, guard.after_ga(dialog, "keep me", "api"))
  end)

  it("INSERT after GA without a readable draft: hold, never send", function()
    local d = guard.after_ga({ verdict = "send", code = "ok", parse = { mode = "insert" } }, "x", "api")
    assert.are.equal("hold", d.verdict)
    assert.are.equal("draft_unknown", d.code)
  end)

  it("ga_timeout: couldn't put … in insert mode only when the draft is unchanged", function()
    local normal_same = { verdict = "ga", code = "normal", parse = { mode = "normal", draft = "d" } }
    assert.are.equal("ga_failed", guard.ga_timeout(normal_same, "d", "api").code)
    assert.are.equal("couldn't put api's prompt in insert mode", guard.ga_timeout(normal_same, "d", "api").reason)
    local normal_changed = { verdict = "ga", code = "normal", parse = { mode = "normal", draft = "" } }
    assert.are.equal("draft_changed", guard.ga_timeout(normal_changed, "d", "api").code)
    local sync_frame = { verdict = "retry", code = "sync" }
    assert.are.equal("ga_failed", guard.ga_timeout(sync_frame, "d", "api").code)
  end)
end)

describe("guard Claude settings", function()
  it("derive_settings: settings.json wins; missing keys mean Claude's defaults; no file: unknown", function()
    assert.are.same(
      { editor_mode = "vim", tui = "fullscreen" },
      guard.derive_settings({ editorMode = "vim", tui = "fullscreen" }, nil)
    )
    assert.are.same({ editor_mode = "vim", tui = "default" }, guard.derive_settings({}, { editorMode = "vim" }))
    assert.are.same(
      { editor_mode = "normal", tui = "default" },
      guard.derive_settings({ editorMode = "normal" }, { editorMode = "vim" })
    )
    assert.are.same({ editor_mode = "normal", tui = "unknown" }, guard.derive_settings(nil, {}))
    assert.are.same({ editor_mode = "unknown", tui = "unknown" }, guard.derive_settings(nil, nil))
  end)

  it("claude_settings reads the files once and again only after a change", function()
    local dir = h.scratch_dir("claude-settings")
    local settings, global = dir .. "/settings.json", dir .. "/claude.json"
    h.write(settings, vim.json.encode({ editorMode = "vim", tui = "fullscreen" }))
    guard._set_settings_paths({ settings = settings, global = global })
    assert.are.same({ editor_mode = "vim", tui = "fullscreen" }, guard.claude_settings())
    h.write(settings, vim.json.encode({ editorMode = "normal" }) .. string.rep(" ", 10)) -- size changes
    assert.are.same({ editor_mode = "normal", tui = "default" }, guard.claude_settings())
    h.write(settings, "{ not json")
    assert.are.same({ editor_mode = "unknown", tui = "unknown" }, guard.claude_settings())
    guard._set_settings_paths(nil)
  end)

  ---Run fn while recording the paths io.open is asked for.
  ---@param fn fun()
  ---@return string[]
  local function opened_paths(fn)
    local real_open = io.open
    local seen = {}
    -- selene: allow(incorrect_standard_library_use)
    io.open = function(path, mode)
      table.insert(seen, path)
      return real_open(path, mode)
    end
    local ok, err = pcall(fn)
    -- selene: allow(incorrect_standard_library_use)
    io.open = real_open
    assert(ok, err)
    return seen
  end

  it("claude_settings does not read .claude.json when settings.json sets editorMode", function()
    local dir = h.scratch_dir("claude-settings-lazy")
    local settings, global = dir .. "/settings.json", dir .. "/claude.json"
    h.write(settings, vim.json.encode({ editorMode = "vim" }))
    h.write(global, vim.json.encode({ editorMode = "normal" }))
    guard._set_settings_paths({ settings = settings, global = global })
    local value
    local seen = opened_paths(function()
      value = guard.claude_settings()
    end)
    assert.are.same({ editor_mode = "vim", tui = "default" }, value)
    assert.is_false(vim.tbl_contains(seen, global), vim.inspect(seen))
    -- A change to .claude.json still invalidates the cache (the key covers both files).
    h.write(global, vim.json.encode({ editorMode = "normal", other = true }))
    h.write(settings, vim.json.encode({ tui = "fullscreen" }))
    seen = opened_paths(function()
      value = guard.claude_settings()
    end)
    assert.is_true(vim.tbl_contains(seen, global), vim.inspect(seen))
    assert.are.same({ editor_mode = "normal", tui = "fullscreen" }, value)
    guard._set_settings_paths(nil)
  end)

  it("claude_settings logs an open error other than a missing file", function()
    local dir = h.scratch_dir("claude-settings-perm")
    local settings, global = dir .. "/settings.json", dir .. "/missing.json"
    h.write(settings, "{}")
    assert(vim.uv.fs_chmod(settings, 0))
    local log_path = require("rex-bridge.log").file()
    os.remove(log_path)
    guard._set_settings_paths({ settings = settings, global = global })
    local value = guard.claude_settings()
    guard._set_settings_paths(nil)
    assert(vim.uv.fs_chmod(settings, 420))
    assert.are.same({ editor_mode = "unknown", tui = "unknown" }, value)
    local content = h.read(log_path) or ""
    assert.is_not_nil(content:find("cannot open Claude settings file", 1, true), content)
    assert.is_not_nil(content:find("settings.json", 1, true))
    -- The missing .claude.json is not worth a log line.
    assert.is_nil(content:find("missing.json", 1, true), content)
  end)
end)

describe("guard rounds with a fake Rex", function()
  local fake
  local rounds -- per block method: list of replies, consumed in order (last one repeats)

  ---@param list table[]
  ---@return table
  local function next_of(list)
    local r = list[1]
    if #list > 1 then
      table.remove(list, 1)
    end
    return r
  end

  before_each(function()
    rounds = {}
    local runner
    runner, fake = h.fake_rex(function(call)
      call.at_ms = vim.uv.hrtime() / 1e6
      local list = rounds[call.block_method]
      if list == nil then
        return { code = 1, stderr = "Error: unexpected call (status=400 code=bad_request)\n" }
      end
      return { code = 0, stdout = vim.json.encode(next_of(list)) }
    end)
    assert.is_true(rex.configure({ bin = "/fake/rex", block = OWN, runner = runner }))
    local dir = h.scratch_dir("guard-settings")
    h.write(dir .. "/settings.json", vim.json.encode({ editorMode = "vim", tui = "fullscreen" }))
    guard._set_settings_paths({ settings = dir .. "/settings.json", global = dir .. "/none.json" })
  end)

  after_each(function()
    guard._set_settings_paths(nil)
    rex.reset()
  end)

  ---@param method string
  ---@return integer
  local function count(method)
    local n = 0
    for _, c in ipairs(fake.calls) do
      if c.block_method == method then
        n = n + 1
      end
    end
    return n
  end

  local function run(opts)
    local got = nil
    guard.run(T, function(d)
      got = d
    end, opts)
    assert.is_true(h.wait_for(function()
      return got ~= nil
    end, 3000))
    return got
  end

  it("gathers process, program_status, modes and format (text, trim, max_bytes) in one round", function()
    rounds = {
      process = { { foreground = FG } },
      program_status = { status("idle") },
      modes = { modes() },
      format = { { content = screen_text("-- INSERT --") } },
    }
    assert.are.equal("send", run().verdict)
    assert.are.equal(4, #fake.calls)
    for _, c in ipairs(fake.calls) do
      assert.are.equal(API, c.block_id)
      assert.is_nil(c.payload.session_id)
      if c.block_method == "format" then
        assert.are.same({ format = "text", trim = true, max_bytes = guard.FORMAT_MAX_BYTES }, c.payload.args)
      end
    end
  end)

  it("a cut format reply (with id): one blob_read with that id and the tail offset", function()
    local text = screen_text("-- INSERT --")
    rounds = {
      process = { { foreground = FG } },
      program_status = { status("idle") },
      modes = { modes() },
      format = { { content = "first part", id = 7, total = 100000, eof = false } },
      blob_read = { { id = 7, data = "partial line\n" .. text, total = 100000, eof = true } },
    }
    assert.are.equal("send", run().verdict)
    assert.are.equal(1, count("blob_read"))
    for _, c in ipairs(fake.calls) do
      if c.block_method == "blob_read" then
        assert.are.same({ id = 7, offset = 100000 - 16384, max_bytes = 32768 }, c.payload.args)
      end
    end
  end)

  it("2026 set in the first round: re-read, then send", function()
    rounds = {
      process = { { foreground = FG } },
      program_status = { status("idle") },
      modes = { modes({ sync = true }), modes() },
      format = { { content = screen_text("-- INSERT --") } },
    }
    assert.are.equal("send", run().verdict)
    assert.are.equal(2, count("modes"))
  end)

  it("2026 set in every round: 4 reads, then hold", function()
    rounds = {
      process = { { foreground = FG } },
      program_status = { status("idle") },
      modes = { modes({ sync = true }) },
      format = { { content = screen_text("-- INSERT --") } },
    }
    local d = run()
    assert.are.equal("sync_hold", d.code)
    assert.are.equal(4, count("modes"))
  end)

  it("NORMAL in two reads 50 ms apart: GA; NORMAL then INSERT: send", function()
    rounds = {
      process = { { foreground = FG } },
      program_status = { status("idle") },
      modes = { modes() },
      format = { { content = screen_text(nil, "d1") } },
    }
    local d = run()
    assert.are.equal("ga", d.verdict)
    assert.are.equal(2, count("format"))
    fake.calls = {}
    rounds.format = { { content = screen_text(nil) }, { content = screen_text("-- INSERT --") } }
    assert.are.equal("send", run().verdict)
  end)

  ---Milliseconds between format calls (fake.calls has no clock: the responder below
  ---stamps each call).
  ---@return number[]
  local function format_gaps()
    local stamps = {}
    for _, c in ipairs(fake.calls) do
      if c.block_method == "format" then
        table.insert(stamps, c.at_ms)
      end
    end
    local gaps = {}
    for i = 2, #stamps do
      table.insert(gaps, stamps[i] - stamps[i - 1])
    end
    return gaps
  end

  it("two-read rule: the second NORMAL read comes ≥ 50 ms after the first", function()
    rounds = {
      process = { { foreground = FG } },
      program_status = { status("idle") },
      modes = { modes() },
      format = { { content = screen_text(nil, "d1") } },
    }
    assert.are.equal("ga", run().verdict)
    local gaps = format_gaps()
    assert.are.equal(1, #gaps)
    assert.is_true(gaps[1] >= guard.NORMAL_RECHECK_MS - 5, vim.inspect(gaps))
  end)

  it("two-read rule: a 2026 frame between two NORMAL reads resets it; GA only after 2 more NORMAL reads", function()
    rounds = {
      process = { { foreground = FG } },
      program_status = { status("idle") },
      modes = { modes(), modes({ sync = true }), modes() },
      format = { { content = screen_text(nil, "d1") } },
    }
    local verdicts = {}
    local real_decide = guard.decide
    guard.decide = function(sn, c)
      local d = real_decide(sn, c)
      table.insert(verdicts, d.verdict)
      return d
    end
    local ok, d = pcall(run)
    guard.decide = real_decide
    assert(ok, d)
    -- NORMAL (recheck), 2026 (retry: reset), NORMAL (recheck again, not ga), NORMAL (ga).
    assert.are.same({ "recheck", "retry", "recheck", "ga" }, verdicts)
    assert.are.equal("ga", d.verdict)
    assert.are.equal(4, count("format"))
  end)

  it("on_round runs before every round's reads (send.lua refreshes its lock there)", function()
    rounds = {
      process = { { foreground = FG } },
      program_status = { status("idle") },
      modes = { modes() },
      format = { { content = screen_text(nil, "d1") } },
    }
    local seen = {}
    local d = run({
      on_round = function()
        table.insert(seen, count("format"))
      end,
    })
    assert.are.equal("ga", d.verdict)
    assert.are.same({ 0, 1 }, seen) -- before round 1 (0 reads) and round 2 (1 read)
  end)

  it("wait_insert: Claude stays NORMAL but the draft changed after GA: draft_changed, not ga_failed", function()
    rounds = {
      process = { { foreground = FG } },
      program_status = { status("idle") },
      modes = { modes() },
      format = { { content = screen_text(nil, "") } },
    }
    local got = nil
    guard.wait_insert(guard.new_ctx(T), "keep me", function(d)
      got = d
    end)
    assert.is_true(h.wait_for(function()
      return got ~= nil
    end, 3000))
    assert.are.equal("draft_changed", got.code)
    assert.matches("press u in Claude to undo", got.reason)
    assert.are.equal(0, count("write"))
  end)

  it("wait_insert never types and gives up after 10 polls when Claude stays NORMAL", function()
    rounds = {
      process = { { foreground = FG } },
      program_status = { status("idle") },
      modes = { modes() },
      format = { { content = screen_text(nil, "d") } },
    }
    local got = nil
    guard.wait_insert(guard.new_ctx(T), "d", function(d)
      got = d
    end)
    assert.is_true(h.wait_for(function()
      return got ~= nil
    end, 3000))
    assert.are.equal("ga_failed", got.code)
    assert.are.equal(guard.GA_MAX_ROUNDS, count("format"))
    assert.are.equal(0, count("write"))
  end)
end)
