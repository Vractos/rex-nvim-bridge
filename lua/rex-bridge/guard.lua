-- rex-bridge.guard: the pre-send check.
--
-- Step A: gather 4 fresh reads in parallel through rex.lua (process,
-- program_status, modes, format). Step B: the tail read, only when the format reply
-- was cut (screen.tail). Step C: decide() is a PURE function of those reads.
--
-- The guard never trusts the agents cache (it follows Rex events and can lag):
-- every decision reads fresh.
-- It never types anything. send.lua types "GA" (at most once per attempt) and the
-- paste; NEVER Esc (it interrupts a working Claude), NEVER Enter or CR (the
-- user always presses Enter).
--
-- Claude's editor mode and screen mode come from its settings files (read-only),
-- re-read only when a file's mtime changed.

local agents = require("rex-bridge.agents")
local log = require("rex-bridge.log")
local rex = require("rex-bridge.rex")
local screen = require("rex-bridge.screen")

---@alias RexBridgeEditorMode "vim"|"normal"|"unknown"
---@alias RexBridgeTui "fullscreen"|"default"|"unknown"

---@class RexBridgeClaudeSettings
---@field editor_mode RexBridgeEditorMode
---@field tui RexBridgeTui

---@class RexBridgeGuardSnapshot  fresh reads of one round (steps A and B)
---@field proc table|nil
---@field status table|nil
---@field modes table|nil
---@field text string|nil
---@field err RexBridgeRexError|nil  the first failed read

---@class RexBridgeGuardCtx
---@field target RexBridgeTarget
---@field settings RexBridgeClaudeSettings
---@field sync_reads integer    rounds already re-read because of mode 2026
---@field normal_seen boolean   the previous round parsed "normal" (two-read rule)
---@field on_round? fun()       called before each round's reads (send.lua refreshes its lock)

---@class RexBridgeGuardOpts
---@field on_round? fun()

---@alias RexBridgeVerdict "send"|"ga"|"hold"|"retry"|"recheck"

---@class RexBridgeGuardDecision
---@field verdict RexBridgeVerdict  retry/recheck are internal: run() re-reads
---@field code string               machine reason, for logs and tests
---@field reason? string            for the user, when verdict == "hold"
---@field parse? RexBridgeScreenParse
---@field fg? table                 the foreground process
---@field clear_target? boolean     the pane is gone or runs no Claude any more
---@field refresh_target? boolean   Claude restarted in the same pane (new pid)

local M = {}

M.SYNC_RETRY_MS = 30 -- DEC 2026 set: re-read after 30 ms ...
M.SYNC_MAX_RETRIES = 3 -- ... up to 3 times, then HOLD
M.NORMAL_RECHECK_MS = 50 -- NORMAL must be seen in two reads 50 ms apart
M.GA_POLL_MS = 60 -- after "GA": poll every 60 ms ...
M.GA_MAX_ROUNDS = 10 -- ... up to 600 ms
M.FORMAT_MAX_BYTES = 65536

M.BRACKETED_PASTE = 2004
local BRACKETED_PASTE = M.BRACKETED_PASTE
local SYNCHRONIZED_OUTPUT = 2026
local OK_STATES = { idle = true, working = true, done = true, error = true }

-- ---------------------------------------------------------------------------
-- Claude settings (read-only)
-- ---------------------------------------------------------------------------

---@class RexBridgeSettingsPaths
---@field settings string   settings.json (editorMode, tui)
---@field global string     .claude.json (editorMode)

---@type RexBridgeSettingsPaths|nil  set by tests
local paths_override = nil
---@type { key: string, value: RexBridgeClaudeSettings }|nil
local settings_cache = nil

---@return RexBridgeSettingsPaths
function M.settings_paths()
  if paths_override ~= nil then
    return paths_override
  end
  local dir = os.getenv("CLAUDE_CONFIG_DIR")
  local home = os.getenv("HOME") or ""
  if dir ~= nil and dir ~= "" then
    return { settings = dir .. "/settings.json", global = dir .. "/.claude.json" }
  end
  return { settings = home .. "/.claude/settings.json", global = home .. "/.claude.json" }
end

---For tests: read Claude's settings from other files (nil = the real ones).
---@param paths RexBridgeSettingsPaths|nil
function M._set_settings_paths(paths)
  paths_override = paths
  settings_cache = nil
end

---Derive editor and screen mode from the decoded files. Pure.
---settings.json wins over .claude.json. A readable file without the key means
---Claude's default ("normal" editor, default screen); no readable file: "unknown".
---@param settings table|nil  decoded settings.json, nil when unreadable
---@param global table|nil    decoded .claude.json, nil when unreadable
---@return RexBridgeClaudeSettings
function M.derive_settings(settings, global)
  local editor = nil
  local tui = nil
  if type(settings) == "table" then
    editor = settings.editorMode
    tui = settings.tui
  end
  if editor == nil and type(global) == "table" then
    editor = global.editorMode
  end
  local readable = type(settings) == "table" or type(global) == "table"
  local editor_mode = "unknown"
  -- Two branches give the same value on purpose: one per reason (any other
  -- editorMode string, or no editorMode in a readable file), as the doc above says.
  -- selene: allow(if_same_then_else)
  if editor == "vim" then
    editor_mode = "vim"
  elseif type(editor) == "string" then
    editor_mode = "normal"
  elseif readable then
    editor_mode = "normal"
  end
  local tui_mode = "unknown"
  -- selene: allow(if_same_then_else)
  if tui == "fullscreen" then
    tui_mode = "fullscreen"
  elseif type(tui) == "string" then
    tui_mode = "default"
  elseif type(settings) == "table" then
    tui_mode = "default"
  end
  return { editor_mode = editor_mode, tui = tui_mode }
end

---@param path string
---@return string  "<mtime sec>.<nsec>:<size>" or "missing"
local function stat_key(path)
  local st = vim.uv.fs_stat(path)
  if st == nil then
    return "missing"
  end
  return ("%d.%d:%d"):format(st.mtime.sec, st.mtime.nsec, st.size)
end

---A missing settings file is normal (Claude's defaults apply); any other open
---error is worth a log line.
---@param open_err string|nil
---@return boolean
local function is_missing_file_error(open_err)
  return open_err ~= nil and open_err:find("No such file or directory", 1, true) ~= nil
end

---@param path string
---@return table|nil
local function read_settings_file(path)
  local fh, open_err = io.open(path, "r")
  if fh == nil then
    if not is_missing_file_error(open_err) then
      log.warn("guard: cannot open Claude settings file", { path = path, err = tostring(open_err) })
    end
    return nil
  end
  local data, read_err = fh:read("*a")
  local closed, close_err = fh:close()
  if data == nil then
    log.warn("guard: cannot read Claude settings file", { path = path, err = tostring(read_err) })
    return nil
  end
  if not closed then
    -- The data is already read; a failed close only leaks nothing worth holding for.
    log.warn("guard: cannot close Claude settings file", { path = path, err = tostring(close_err) })
  end
  local ok, value = pcall(vim.json.decode, data, { luanil = { object = true, array = true } })
  if not ok or type(value) ~= "table" then
    log.warn("guard: Claude settings file is not a JSON object", { path = path, err = tostring(value) })
    return nil
  end
  return value
end

---Claude's editor mode and screen mode. Re-read only when a file changed (fs_stat).
---.claude.json (often large) is read only when settings.json does not set editorMode,
---because derive_settings never looks at it in that case.
---@return RexBridgeClaudeSettings
function M.claude_settings()
  local p = M.settings_paths()
  local key = stat_key(p.settings) .. "|" .. stat_key(p.global)
  if settings_cache ~= nil and settings_cache.key == key then
    return settings_cache.value
  end
  local settings = read_settings_file(p.settings)
  local global = nil
  if type(settings) ~= "table" or settings.editorMode == nil then
    global = read_settings_file(p.global)
  end
  local value = M.derive_settings(settings, global)
  settings_cache = { key = key, value = value }
  log.debug("guard: Claude settings read", { editor_mode = value.editor_mode, tui = value.tui })
  return value
end

-- ---------------------------------------------------------------------------
-- Step C: the decision (pure)
-- ---------------------------------------------------------------------------

---Is DEC private mode `number` set? Unset modes are listed too, with set = false
---(checked against Rex API revision 31): test `.set == true`, never that the entry
---exists. Pure.
---@param modes table|nil  the modes reply
---@param number integer
---@return boolean
function M.dec_mode_set(modes, number)
  local list = type(modes) == "table" and modes.modes or nil
  if type(list) ~= "table" then
    return false
  end
  for _, m in ipairs(list) do
    -- DEC entries have no `ansi` key; an ANSI mode can have the same number.
    if type(m) == "table" and m.number == number and not m.ansi and m.set == true then
      return true
    end
  end
  return false
end

---@param target RexBridgeTarget
---@return string
local function name_of(target)
  return (target.label ~= nil and target.label ~= "") and target.label or "Claude"
end

---@param code string
---@param reason string
---@param extra? table
---@return RexBridgeGuardDecision
local function hold(code, reason, extra)
  local d = { verdict = "hold", code = code, reason = reason }
  for k, v in pairs(extra or {}) do
    d[k] = v
  end
  return d
end

---The pre-send decision from one round of fresh reads. The checks run in order and
---the first one that fails decides. Pure.
---@param snap RexBridgeGuardSnapshot
---@param ctx RexBridgeGuardCtx
---@return RexBridgeGuardDecision
function M.decide(snap, ctx)
  local name = name_of(ctx.target)
  if snap.err ~= nil then
    if snap.err.code == "not_found" or snap.err.code == "target_gone" then
      return hold("gone", ("%s pane is gone"):format(name), { clear_target = true })
    end
    return hold("read_failed", ("cannot read %s's pane (%s): %s"):format(name, snap.err.code, snap.err.msg or ""))
  end
  local fg = type(snap.proc) == "table" and snap.proc.foreground or nil
  if not agents.is_claude_proc(fg) then
    return hold("not_claude", "Claude is not running in that pane", { clear_target = true })
  end
  local refresh = fg.pid ~= ctx.target.pid or fg.name ~= ctx.target.proc_name
  local root = agents.split_records(type(snap.status) == "table" and snap.status.records or nil)
  if type(root) ~= "table" or root.effective_app ~= agents.CLAUDE_APP or not agents.owner_matches(root, fg) then
    return hold("no_status", "Claude's state can't be read", { fg = fg, refresh_target = refresh })
  end
  if not OK_STATES[root.state] then
    local what
    if root.state == "blocked" then
      what = ("%s is waiting for your %s"):format(name, type(root.kind) == "string" and root.kind or "answer")
    else
      what = ("%s reports an unknown state (%s)"):format(name, tostring(root.state))
    end
    return hold(root.state == "blocked" and "blocked" or "state", what, { fg = fg, refresh_target = refresh })
  end
  local tui = ctx.settings.tui
  local scr = type(snap.modes) == "table" and snap.modes.screen or nil
  -- Rex: "Treat any other value as 'primary'".
  local shown = scr == "alternate" and "alternate" or "primary"
  local expected = (tui == "fullscreen" and "alternate") or (tui == "default" and "primary") or nil
  if expected ~= nil and shown ~= expected then
    return hold("screen", "Claude's screen isn't showing its prompt", { fg = fg, refresh_target = refresh })
  end
  if not M.dec_mode_set(snap.modes, BRACKETED_PASTE) then
    return hold("no_bracketed_paste", "bracketed paste is off in that pane", { fg = fg, refresh_target = refresh })
  end
  if M.dec_mode_set(snap.modes, SYNCHRONIZED_OUTPUT) then
    if ctx.sync_reads < M.SYNC_MAX_RETRIES then
      return { verdict = "retry", code = "sync", fg = fg, refresh_target = refresh }
    end
    return hold("sync_hold", "Claude's screen is in the middle of a redraw", { fg = fg, refresh_target = refresh })
  end
  local parse = screen.parse(snap.text)
  local extra = { fg = fg, refresh_target = refresh, parse = parse }
  if parse.mode == "dialog" or parse.mode == "unknown" or parse.mode == "visual" or parse.mode == "other" then
    local detail = parse.reason or parse.label or parse.mode
    return hold("prompt", ("Claude's prompt isn't showing (%s)"):format(detail), extra)
  end
  local editor = ctx.settings.editor_mode
  if editor == "normal" then
    -- Not vim: no mode check and never the GA path; the box was found.
    return vim.tbl_extend("force", { verdict = "send", code = "ok" }, extra)
  end
  if parse.mode == "insert" then
    return vim.tbl_extend("force", { verdict = "send", code = "ok" }, extra)
  end
  -- parse.mode == "normal"
  if editor == "unknown" then
    -- Without the vim label we cannot tell a non-vim prompt from vim NORMAL, and "GA"
    -- typed into a non-vim prompt is text. So hold.
    return hold("editor_unknown", "Claude's editor mode can't be read (see ~/.claude/settings.json)", extra)
  end
  if not ctx.normal_seen then
    return vim.tbl_extend("force", { verdict = "recheck", code = "normal_once" }, extra)
  end
  return vim.tbl_extend("force", { verdict = "ga", code = "normal" }, extra)
end

---The draft_changed hold when a parse shows a draft other than the one before GA.
---This catches a pending operator or count in Claude (`d` then "GA" acts as `dG`
---then `A`); the user can undo it with u in Claude. Pure.
---@param d RexBridgeGuardDecision
---@param draft_before string|nil
---@param name string
---@return RexBridgeGuardDecision|nil  nil when the parse has no draft or the same one
function M.draft_changed(d, draft_before, name)
  local after = d.parse and d.parse.draft or nil
  if after == nil or screen.same_draft(draft_before, after) then
    return nil
  end
  return hold(
    "draft_changed",
    ("%s's draft changed when I moved to its end: press u in Claude to undo"):format(name),
    { parse = d.parse, fg = d.fg }
  )
end

---The decision after "GA" was typed, for one poll round. Pure. "send" only for
---INSERT with the same draft as before GA. A changed draft wins over any other hold
---reason: the user must hear "press u".
---@param d RexBridgeGuardDecision  decide() of this round
---@param draft_before string|nil
---@param name string
---@return RexBridgeGuardDecision|nil  nil = keep polling
function M.after_ga(d, draft_before, name)
  if d.verdict == "hold" then
    return M.draft_changed(d, draft_before, name) or d
  end
  if d.verdict == "send" then
    if d.parse == nil or d.parse.draft == nil then
      -- INSERT without a readable draft: cannot prove the draft is unchanged.
      return hold("draft_unknown", ("%s's draft can't be read after GA"):format(name), { fg = d.fg })
    end
    return M.draft_changed(d, draft_before, name) or d
  end
  return nil -- still NORMAL, or a 2026 frame: poll again (never type GA twice)
end

---The hold when the GA poll ran out of rounds, or draft_changed when the last parse
---shows a changed draft. Pure.
---@param d RexBridgeGuardDecision  decide() of the last round
---@param draft_before string|nil
---@param name string
---@return RexBridgeGuardDecision
function M.ga_timeout(d, draft_before, name)
  return M.draft_changed(d, draft_before, name)
    or hold("ga_failed", ("couldn't put %s's prompt in insert mode"):format(name), { parse = d.parse })
end

-- ---------------------------------------------------------------------------
-- Steps A and B: fresh reads (async)
-- ---------------------------------------------------------------------------

---@param block_id string
---@param method string
---@param args table|nil
---@return RexBridgeCall
local function block_call(block_id, method, args)
  return function(cb)
    rex.block(block_id, method, args, cb)
  end
end

---One round of fresh reads: 4 calls in parallel, then the tail only when needed.
---@param block_id string
---@param cb fun(snap: RexBridgeGuardSnapshot)
function M.gather(block_id, cb)
  rex.all({
    block_call(block_id, "process"),
    block_call(block_id, "program_status"),
    block_call(block_id, "modes"),
    block_call(block_id, "format", { format = "text", trim = true, max_bytes = M.FORMAT_MAX_BYTES }),
  }, function(results, first_err)
    local snap = { proc = results[1], status = results[2], modes = results[3], err = first_err }
    if first_err ~= nil then
      cb(snap)
      return
    end
    screen.tail(block_id, results[4], function(text, err)
      snap.text = text
      snap.err = err
      cb(snap)
    end)
  end)
end

---@param target RexBridgeTarget
---@param opts? RexBridgeGuardOpts
---@return RexBridgeGuardCtx
function M.new_ctx(target, opts)
  return {
    target = target,
    settings = M.claude_settings(),
    sync_reads = 0,
    normal_seen = false,
    on_round = opts and opts.on_round or nil,
  }
end

---@param ctx RexBridgeGuardCtx
local function before_round(ctx)
  if ctx.on_round ~= nil then
    ctx.on_round()
  end
end

---Run the check: rounds of gather + decide until a final verdict (send, ga or
---hold). cb(decision, ctx).
---@param target RexBridgeTarget
---@param cb fun(d: RexBridgeGuardDecision, ctx: RexBridgeGuardCtx)
---@param opts? RexBridgeGuardOpts
function M.run(target, cb, opts)
  local ctx = M.new_ctx(target, opts)
  local function round()
    before_round(ctx)
    M.gather(target.block_id, function(snap)
      local d = M.decide(snap, ctx)
      log.debug("guard: round", { block = target.block_id, verdict = d.verdict, code = d.code })
      if d.verdict == "retry" then
        ctx.sync_reads = ctx.sync_reads + 1
        ctx.normal_seen = false -- the two NORMAL reads must be in a row
        vim.defer_fn(round, M.SYNC_RETRY_MS)
        return
      end
      if d.verdict == "recheck" then
        ctx.normal_seen = true
        vim.defer_fn(round, M.NORMAL_RECHECK_MS)
        return
      end
      cb(d, ctx)
    end)
  end
  round()
end

---After "GA" was typed: poll every 60 ms, up to 600 ms, until INSERT. Never types.
---cb(decision): "send" (INSERT, same draft) or "hold" with the reason.
---@param ctx RexBridgeGuardCtx
---@param draft_before string|nil
---@param cb fun(d: RexBridgeGuardDecision)
function M.wait_insert(ctx, draft_before, cb)
  local rounds = 0
  local name = name_of(ctx.target)
  ctx.normal_seen = true
  local function round()
    rounds = rounds + 1
    before_round(ctx)
    M.gather(ctx.target.block_id, function(snap)
      -- A 2026 frame only means "poll again" here: ignore the sync retry budget.
      ctx.sync_reads = 0
      local d = M.decide(snap, ctx)
      local final = M.after_ga(d, draft_before, name)
      if final ~= nil then
        cb(final)
        return
      end
      if rounds >= M.GA_MAX_ROUNDS then
        cb(M.ga_timeout(d, draft_before, name))
        return
      end
      vim.defer_fn(round, M.GA_POLL_MS)
    end)
  end
  vim.defer_fn(round, M.GA_POLL_MS)
end

return M
