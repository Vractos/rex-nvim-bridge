-- rex-bridge.send: the send pipeline, from the key to the paste.
--
--   key -> form.capture_* + form.decide (sync, may write the file first)
--       -> queue (one send at a time in this Neovim, FIFO)
--       -> target.resolve (validate / auto-pick / picker)
--       -> render the payload (paths relative to Claude's cwd)
--       -> STATE/locks/<target block uuid> (no two Neovims type into one Claude)
--       -> guard.run: SEND | GA | HOLD
--       -> GA path: write "GA" once, guard.wait_insert, compare the draft
--       -> fresh `modes` read: 2004 must still be on
--       -> paste: block.event {type = "paste"} (bracketed when 2004 is on)
--       -> <leader>aA: bridge_focus (jump.lua) after the paste
--
-- Never Esc (it interrupts a working Claude) and never Enter or CR into Claude:
-- the paste is a draft and the user presses Enter. The only keys ever typed are
-- "GA", at most once per attempt.
--
-- Gotcha: Rex delivers a paste unbracketed when 2004 is off at that moment, and
-- then turns every LF into CR, i.e. Enter (checked against Rex API revision 31). So
-- the pasted text never ENDS with a line break (paste_text) and 2004 is read again
-- right before block.event. A one-item send has no line break at all.
--
-- Held text stays in an in-memory list (held()), :RexBridge retry sends it again
-- through the full guard, :RexBridge yank copies it. TODO(roadmap): a persistent
-- hold store (kept per target pane, with a "Not sent" float and auto-release) will
-- replace this list.

local form = require("rex-bridge.form")
local guard = require("rex-bridge.guard")
local jump = require("rex-bridge.jump")
local log = require("rex-bridge.log")
local picker = require("rex-bridge.picker")
local rex = require("rex-bridge.rex")
local state = require("rex-bridge.state")
local target = require("rex-bridge.target")
local config = require("rex-bridge.config")

---@class RexBridgeSendPart  one item of a send: a capture to render, or ready text
---@field cap? RexBridgeCapture
---@field rule? RexBridgeFormRule
---@field text? string

---@class RexBridgeSendJob
---@field parts RexBridgeSendPart[]
---@field jump boolean   <leader>aA: focus Claude after the paste
---@field src string     short description for messages
---@field gen? integer   the reset() generation the job started in (set by run_next)

---What reached the target pane before a hold:
---* "nothing": nothing was typed in that pane
---* "ga": "GA" was typed, nothing was pasted
---* "ga_unsure": typing "GA" failed in a way that may still have reached Claude
---* "paste_unsure": the paste failed in a way that may still have reached Claude
---* "ga_paste_unsure": "GA" was typed, then the paste failed that way
---@alias RexBridgeTyped "nothing"|"ga"|"ga_unsure"|"paste_unsure"|"ga_paste_unsure"

---@class RexBridgeHeldItem
---@field parts RexBridgeSendPart[]
---@field src string
---@field reason string
---@field target_block string|nil
---@field created_at integer
---@field unsure boolean  the failed attempt may have reached Claude: retry asks first

---@class RexBridgeSendSettings
---@field ref_style RexBridgeRefStyle
---@field lock_stale_ms integer

local M = {}

M.LOCK_RETRY_MS = 100 -- busy lock: retry every 100 ms
M.GA = "GA" -- the only keys ever typed into Claude

---@type RexBridgeSendSettings
local settings = { ref_style = config.defaults.ref_style, lock_stale_ms = config.defaults.lock_stale_ms }
---@type RexBridgeSendJob[]
local queue = {}
local busy = false
---@type RexBridgeHeldItem[]
local held_items = {}
-- Bumped by reset(). A job remembers the generation it started in; when they differ,
-- the job's later steps (typing, holding, finishing) do nothing, so a send still in
-- flight cannot type, refill the held list or clear `busy` after a reset.
local generation = 0

---@param cfg RexBridgeConfig
function M.configure(cfg)
  settings = { ref_style = cfg.ref_style, lock_stale_ms = cfg.lock_stale_ms }
end

---Forget the queue and the held text (setup() again, tests). A send in flight is
---abandoned: it types nothing more, holds nothing and does not finish the new queue.
function M.reset()
  generation = generation + 1
  queue = {}
  busy = false
  held_items = {}
end

---@return integer queued, boolean busy
function M.pending()
  return #queue, busy
end

---A copy of the held items.
---@return RexBridgeHeldItem[]
function M.held()
  return vim.deepcopy(held_items)
end

---@param t RexBridgeTarget|nil
---@return string
local function name_of(t)
  if t ~= nil and t.label ~= "" then
    return t.label
  end
  return "Claude"
end

---Render the parts of a job against Claude's cwd: one item per line (a line break
---inside a bracketed paste does not submit). Each
---form.render payload ends with "\n"; the parts are joined so that the result ends
---with exactly one "\n" (paste_text then replaces it).
---@param parts RexBridgeSendPart[]
---@param cwd string
---@return string|nil text
---@return string|nil err
function M.render_parts(parts, cwd)
  local out = {}
  local ctx = { cwd = cwd or "", home = vim.env.HOME or "", ref_style = settings.ref_style }
  for _, part in ipairs(parts) do
    local text, err = part.text, nil
    if text == nil then
      text, err = form.render(part.cap, part.rule, ctx)
      if text == nil then
        return nil, err
      end
    end
    table.insert(out, (text:gsub("\n+$", "")))
  end
  return table.concat(out, "\n") .. "\n", nil
end

---The text that goes into the paste event. Pure.
---* The final line break becomes one space: if 2004 went off just before delivery,
---  Rex would turn a final LF into Enter. The space also ends an @-mention, so no
---  completion is left open at the end of the draft (not yet checked against a real
---  Claude Code; may need adjusting).
---* A draft that is not empty gets one space before the item, never a line break
---  (a leading LF would be Enter for the user's own draft in the same case).
---@param rendered string    render_parts output
---@param draft string|nil   the prompt box text the guard read (nil = unknown)
---@return string
function M.paste_text(rendered, draft)
  local body = rendered:gsub("\n+$", "")
  local sep = (draft ~= nil and draft ~= "") and " " or ""
  return sep .. body .. " "
end

-- ---------------------------------------------------------------------------
-- Hold (in memory, see the header)
-- ---------------------------------------------------------------------------

---Did reset() run since this job started?
---@param job RexBridgeSendJob
---@return boolean
local function is_stale(job)
  return job.gen ~= nil and job.gen ~= generation
end

---A Rex error after which the write may still have reached Claude: the process timed
---out or was killed (exit 130 is rex's own SIGTERM/SIGINT exit), or it exited 0 but
---its reply could not be decoded. Pure.
---@param err RexBridgeRexError
---@return boolean
function M.is_ambiguous_error(err)
  local code = err.code or ""
  return code == "timeout" or code == "exit_130" or code == "bad_json" or code:match("^signal_") ~= nil
end

---@type table<RexBridgeTyped, string>
local TYPED_NOTES = {
  nothing = "nothing was typed in that pane",
  ga = "GA was typed there, nothing pasted",
  ga_unsure = "GA may have been typed there, nothing pasted",
  paste_unsure = "the paste may have reached %s",
  ga_paste_unsure = "GA was typed there and the paste may have reached %s",
}

---@param typed RexBridgeTyped
---@return boolean
local function is_unsure(typed)
  return typed == "ga_unsure" or typed == "paste_unsure" or typed == "ga_paste_unsure"
end

---Keep the text and tell the user, in one line. A job abandoned by reset() keeps
---nothing (reset() forgot the held text on purpose).
---@param job RexBridgeSendJob
---@param t RexBridgeTarget|nil
---@param reason string
---@param typed RexBridgeTyped
local function keep(job, t, reason, typed)
  if is_stale(job) then
    log.warn("send: reset during the send; not kept", { src = job.src, reason = reason, typed = typed })
    return
  end
  local unsure = is_unsure(typed)
  table.insert(held_items, {
    parts = job.parts,
    src = job.src,
    reason = reason,
    target_block = t and t.block_id or nil,
    created_at = os.time(),
    unsure = unsure,
  })
  local note = TYPED_NOTES[typed]:format(name_of(t))
  local msg
  if unsure then
    msg = ("Maybe sent: %s · kept %s · %s · check that pane before :RexBridge retry, :RexBridge yank copies it"):format(
      reason,
      job.src,
      note
    )
  else
    msg = ("Not sent: %s · kept %s · %s · :RexBridge retry sends it, :RexBridge yank copies it"):format(
      reason,
      job.src,
      note
    )
  end
  log.notify("warn", msg, { held = #held_items, typed = typed })
end

-- ---------------------------------------------------------------------------
-- Lock
-- ---------------------------------------------------------------------------

---@param t RexBridgeTarget
---@return string|nil name
---@return string|nil err
local function lock_name(t)
  local uuid, err = state.block_uuid(t.block_id)
  if uuid == nil then
    return nil, err and err.msg or "bad block id"
  end
  return uuid, nil
end

---Take STATE/locks/<target block uuid>; retry every 100 ms while another Neovim
---holds it. A lock older than lock_stale_ms is removed by state.lock_acquire, so
---after that long plus one second something is wrong: give up.
---@param name string
---@param cb fun(ok: boolean, err: string|nil)
local function acquire_lock(name, cb)
  local deadline = vim.uv.now() + settings.lock_stale_ms + 1000
  local function try()
    local ok, err = state.lock_acquire(name, { stale_ms = settings.lock_stale_ms })
    if ok then
      cb(true, nil)
      return
    end
    if err ~= nil and err.code == "busy" and vim.uv.now() < deadline then
      vim.defer_fn(try, M.LOCK_RETRY_MS)
      return
    end
    if err ~= nil and err.code == "busy" then
      cb(false, "another Neovim is sending to that Claude")
      return
    end
    cb(false, "cannot take the send lock: " .. (err and err.msg or "?"))
  end
  try()
end

---@param name string
local function release_lock(name)
  local ok, err = state.lock_release(name)
  if not ok then
    -- not_owner: ours went stale and another Neovim took it; nothing to undo.
    log.warn("send: lock release", { lock = name, code = err and err.code, err = err and err.msg })
  end
end

-- ---------------------------------------------------------------------------
-- Pipeline
-- ---------------------------------------------------------------------------

---Apply what the guard learned about the target (fresh reads only).
---@param t RexBridgeTarget
---@param d RexBridgeGuardDecision
local function apply_target_hints(t, d)
  if d.clear_target then
    target.clear_if_current(t, "guard: " .. d.code)
    return
  end
  if d.refresh_target then
    -- Claude restarted in the same pane: validate() updates pid and cwd.
    target.validate(function() end)
  end
end

---Read `modes` again right before the paste: the guard's read is one round older,
---and an unbracketed paste turns LF into Enter (see the header).
---@param t RexBridgeTarget
---@param cb fun(reason: string|nil)  nil when 2004 is still on
local function recheck_bracketed(t, cb)
  rex.block(t.block_id, "modes", nil, function(modes, err)
    if err ~= nil then
      cb(("cannot read %s's modes before the paste (%s): %s"):format(name_of(t), err.code, err.msg or ""))
      return
    end
    if not guard.dec_mode_set(modes, guard.BRACKETED_PASTE) then
      cb("bracketed paste went off just before the paste")
      return
    end
    cb(nil)
  end)
end

---@param t RexBridgeTarget
---@param text string
---@param cb fun(err: RexBridgeRexError|nil)
local function paste(t, text, cb)
  -- Rex brackets the paste when the program set 2004 (just re-checked).
  rex.call(
    "block.event",
    { block_id = t.block_id, event = { type = "paste", payload = { text = text } } },
    function(_, err)
      cb(err)
    end
  )
end

---Is the send lock still ours? Refreshes it too (state.lock_touch).
---@param lock string
---@return string|nil reason  nil when still ours
local function lock_still_ours(lock)
  local ok, err = state.lock_touch(lock)
  if ok then
    return nil
  end
  if err ~= nil and err.code == "not_owner" then
    return "another Neovim took over the send lock"
  end
  return "cannot refresh the send lock: " .. (err and err.msg or "?")
end

---@param job RexBridgeSendJob
---@param t RexBridgeTarget
local function after_paste(job, t)
  log.notify("info", ("Draft in %s, Enter not pressed"):format(name_of(t)))
  if job.jump then
    jump.focus_block(t.block_id, name_of(t), function(outcome)
      if outcome == "gone" then
        target.clear_if_current(t, "bridge_focus: pane gone")
      end
    end)
  end
end

---A job abandoned by reset() must not type anything more. Logs and returns true when
---that is the case; the caller then finishes without writing.
---@param job RexBridgeSendJob
---@param step string  what was about to happen, for the log
---@return boolean
local function stop_if_stale(job, step)
  if not is_stale(job) then
    return false
  end
  log.warn("send: reset during the send; stopped before " .. step, { src = job.src })
  return true
end

---With the lock held: guard, maybe GA, paste. finish() releases the lock.
---Before each write into Claude ("GA", the paste) the lock must still be ours: a
---send can outlast lock_stale_ms (each Rex call may take 5.5 s), and the lock is
---refreshed at every guard round.
---@param job RexBridgeSendJob
---@param t RexBridgeTarget
---@param text string   render_parts output
---@param lock string   the lock name
---@param finish fun()
local function guarded_send(job, t, text, lock, finish)
  ---@param typed_ga boolean
  ---@param draft string|nil  the draft the last guard round read
  local function do_paste(typed_ga, draft)
    local before = typed_ga and "ga" or "nothing"
    recheck_bracketed(t, function(off_reason)
      if stop_if_stale(job, "the paste") then
        finish()
        return
      end
      local reason = off_reason or lock_still_ours(lock)
      if reason ~= nil then
        keep(job, t, reason, before)
        finish()
        return
      end
      paste(t, M.paste_text(text, draft), function(err)
        if err ~= nil then
          -- A timed-out or killed paste may still have been delivered: say so, so
          -- that a retry does not paste the same text twice unnoticed.
          local typed = M.is_ambiguous_error(err) and (typed_ga and "ga_paste_unsure" or "paste_unsure") or before
          keep(job, t, ("the paste failed (%s): %s"):format(err.code, err.msg), typed)
          finish()
          return
        end
        finish()
        after_paste(job, t)
      end)
    end)
  end
  local function on_round()
    local reason = lock_still_ours(lock)
    if reason ~= nil then
      -- Not fatal here (nothing is typed in a round); the check before each write holds.
      log.warn("send: lock refresh during the guard", { lock = lock, reason = reason })
    end
  end
  guard.run(t, function(d, ctx)
    apply_target_hints(t, d)
    if stop_if_stale(job, "typing") then
      finish()
      return
    end
    if d.verdict == "send" then
      do_paste(false, d.parse and d.parse.draft or nil)
      return
    end
    if d.verdict ~= "ga" then
      keep(job, t, d.reason or d.code, "nothing")
      finish()
      return
    end
    -- GA path (Claude's prompt is in vim NORMAL): typed once; then poll for INSERT and compare drafts.
    local draft_before = d.parse and d.parse.draft or nil
    local lock_reason = lock_still_ours(lock)
    if lock_reason ~= nil then
      keep(job, t, lock_reason, "nothing")
      finish()
      return
    end
    rex.block(t.block_id, "write", { data = M.GA }, function(_, err)
      if err ~= nil then
        local typed = M.is_ambiguous_error(err) and "ga_unsure" or "nothing"
        keep(job, t, ("cannot type GA (%s): %s"):format(err.code, err.msg), typed)
        finish()
        return
      end
      guard.wait_insert(ctx, draft_before, function(d2)
        if d2.verdict == "send" then
          do_paste(true, d2.parse and d2.parse.draft or nil)
          return
        end
        keep(job, t, d2.reason or d2.code, "ga")
        finish()
      end)
    end)
  end, { on_round = on_round })
end

---@param job RexBridgeSendJob
---@param t RexBridgeTarget
---@param done fun()
local function with_target(job, t, done)
  local text, render_err = M.render_parts(job.parts, t.cwd)
  if text == nil then
    log.notify("error", "cannot build the text to send: " .. tostring(render_err))
    done()
    return
  end
  local name, name_err = lock_name(t)
  if name == nil then
    keep(job, t, "bad target: " .. tostring(name_err), "nothing")
    done()
    return
  end
  acquire_lock(name, function(ok, lock_err)
    if not ok then
      keep(job, t, lock_err or "lock failed", "nothing")
      done()
      return
    end
    if stop_if_stale(job, "the guard") then
      release_lock(name)
      done()
      return
    end
    guarded_send(job, t, text, name, function()
      release_lock(name)
      done()
    end)
  end)
end

---@param job RexBridgeSendJob
---@param done fun()
local function start(job, done)
  target.resolve(function(t, outcome, err)
    if outcome == "ok" and t ~= nil then
      with_target(job, t, done)
      return
    end
    if outcome == "pick" then
      picker.open({
        on_choose = function(chosen)
          with_target(job, chosen, done)
        end,
        on_cancel = function()
          keep(job, nil, "no Claude was chosen", "nothing")
          done()
        end,
      })
      return
    end
    if outcome == "none" then
      -- TODO(roadmap): an offer to start Claude in a new pane will replace this hold.
      keep(job, nil, "no Claude runs in this Rex session", "nothing")
      done()
      return
    end
    keep(job, nil, ("cannot find a Claude (%s): %s"):format(err and err.code or "?", err and err.msg or "?"), "nothing")
    done()
  end, { purpose = "send" })
end

local function run_next()
  if busy then
    return
  end
  local job = table.remove(queue, 1)
  if job == nil then
    return
  end
  busy = true
  job.gen = generation
  local finished = false
  start(job, function()
    if finished then
      log.error("send: a job finished twice; second finish ignored", { src = job.src })
      return
    end
    finished = true
    if is_stale(job) then
      -- reset() already cleared `busy`; a job of the new generation may be running.
      log.debug("send: a job from before a reset finished", { src = job.src })
      return
    end
    busy = false
    vim.schedule(run_next)
  end)
end

---Queue a job (one send at a time in this Neovim, FIFO).
---@param job RexBridgeSendJob
function M.enqueue(job)
  table.insert(queue, job)
  run_next()
end

-- ---------------------------------------------------------------------------
-- Entry points
-- ---------------------------------------------------------------------------

---Bytes of a capture's text, for the size confirm.
---@param cap RexBridgeCapture
---@return string
local function capture_text(cap)
  return table.concat(cap.lines, "\n")
end

---Decide the form (may write the file first), confirm a big text, queue it.
---@param cap RexBridgeCapture
---@param opts { jump: boolean }
---@return boolean queued
function M.submit_capture(cap, opts)
  local rule = form.decide(cap)
  if rule.form == "error" then
    log.notify("warn", rule.msg or "nothing to send")
    return false
  end
  if rule.notify ~= nil then
    log.notify("warn", rule.notify)
  end
  if (rule.form == "snippet" or rule.form == "inline") and form.too_big(capture_text(cap)) then
    local answer = vim.fn.confirm(
      ("Send %d lines (%d KB) to Claude?"):format(#cap.lines, math.floor(#capture_text(cap) / 1024)),
      "&Send\n&Cancel",
      2
    )
    if answer ~= 1 then
      log.notify("info", "not sent")
      return false
    end
  end
  local part = { cap = cap, rule = rule }
  -- The summary uses the payload as it would look relative to Neovim's cwd.
  local preview =
    form.render(cap, rule, { cwd = vim.uv.cwd() or "", home = vim.env.HOME or "", ref_style = settings.ref_style })
  M.enqueue({ parts = { part }, jump = opts.jump, src = form.summary(preview or "text") })
  return true
end

---@return boolean
local function in_visual()
  local m = vim.fn.mode()
  return m == "v" or m == "V" or m == "\22"
end

---`<leader>aa` (x: the selection, form chosen automatically; n: a file ref of the
---current buffer) and `<leader>aA` (the same, then jump to Claude).
---@param opts { jump: boolean }
---@return fun()
function M.key_send(opts)
  return function()
    if in_visual() then
      local cap, err = form.capture_selection(false)
      if cap == nil then
        log.notify("warn", err or "no selection")
        return
      end
      M.submit_capture(cap, opts)
      return
    end
    M.submit_capture(form.capture_normal("file"), opts)
  end
end

---`<leader>at`: force exact text (x: the selection; n: the current line).
---@return fun()
function M.key_text()
  return function()
    if in_visual() then
      local cap, err = form.capture_selection(true)
      if cap == nil then
        log.notify("warn", err or "no selection")
        return
      end
      M.submit_capture(cap, { jump = false })
      return
    end
    M.submit_capture(form.capture_normal("line"), { jump = false })
  end
end

---@return integer  held items whose failed attempt may have reached Claude
local function count_unsure()
  local n = 0
  for _, item in ipairs(held_items) do
    if item.unsure then
      n = n + 1
    end
  end
  return n
end

---`:RexBridge retry`: send all held text again, as one message, through the full
---guard. Items held again stay held. When a held item's failed attempt may have
---reached Claude, the first retry only warns (and clears that mark); the next retry
---sends.
function M.retry()
  if #held_items == 0 then
    log.notify("info", "no held text")
    return
  end
  local unsure = count_unsure()
  if unsure > 0 then
    for _, item in ipairs(held_items) do
      item.unsure = false
    end
    log.notify(
      "warn",
      ("%d held item(s) may already be in Claude's prompt: check that pane, then run :RexBridge retry again to send anyway"):format(
        unsure
      )
    )
    return
  end
  local items = held_items
  held_items = {}
  local parts = {}
  for _, item in ipairs(items) do
    vim.list_extend(parts, item.parts)
  end
  local src = #items == 1 and items[1].src or (("%d held items"):format(#items))
  M.enqueue({ parts = parts, jump = false, src = src })
end

---`:RexBridge yank`: copy all held text to the + and " registers.
function M.yank()
  if #held_items == 0 then
    log.notify("info", "no held text")
    return
  end
  local t = target.get()
  local parts = {}
  for _, item in ipairs(held_items) do
    vim.list_extend(parts, item.parts)
  end
  local text, err = M.render_parts(parts, t and t.cwd or "")
  if text == nil then
    log.notify("error", "cannot build the held text: " .. tostring(err))
    return
  end
  vim.fn.setreg('"', text)
  local ok, clip_err = pcall(vim.fn.setreg, "+", text)
  if not ok then
    log.notify("warn", 'held text copied to the " register only: ' .. tostring(clip_err))
    return
  end
  log.notify("info", ('held text copied (%d item(s)) to the + and " registers'):format(#held_items))
end

---`:RexBridge check`: the guard's decision for the target, without typing anything
---(a dry run).
---@param cb? fun(d: RexBridgeGuardDecision|nil, outcome: string)
function M.check(cb)
  target.resolve(function(t, outcome, err)
    if outcome ~= "ok" or t == nil then
      local msg = outcome == "pick" and "several Claudes run and none is the target (<leader>as picks one)"
        or outcome == "none" and "no Claude runs in this Rex session"
        or ("cannot find a Claude (%s)"):format(err and err.code or "?")
      log.notify("info", "check: " .. msg)
      if cb ~= nil then
        cb(nil, outcome)
      end
      return
    end
    guard.run(t, function(d)
      local what = d.verdict == "send" and "SEND (paste now)"
        or d.verdict == "ga" and "GA, then paste (Claude is in vim NORMAL)"
        or ("HOLD: " .. (d.reason or d.code))
      log.notify("info", ("check %s: %s · nothing was typed"):format(name_of(t), what))
      if cb ~= nil then
        cb(d, outcome)
      end
    end)
  end, { purpose = "send" })
end

return M
