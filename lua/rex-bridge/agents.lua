-- rex-bridge.agents: which Claudes run in this session and what they are doing.
-- The cache is fed by a scan (session.view + process and program_status per
-- terminal block) and by watch.lua's events. It is for display (statusline, picker)
-- and release triggers only; the pre-send guard reads fresh.
--
-- Rules (checked against Rex API revision 31):
-- * Claude is recognised by its foreground process, never by name == "claude": the
--   process name of Claude 2.1.337 is its version string ("2.1.337").
-- * Only the ROOT program_status record counts (id nil or ""), and only when its
--   effective_app is "claude-code". Child records are background tasks; they are
--   only counted.
-- * Owner rule: the record's owner pid AND name must equal the foreground's. A
--   missing owner, or a name mismatch with the same pid (pids are reused), is a
--   mismatch: the state shows as "unknown".
-- * Event order: a new record can arrive BEFORE the process_changed of its owner.
--   On a mismatch caused by an event, the shown state is kept and `process` is
--   re-read before anything is marked.
-- * An idle record outlives its owner, so "a claude-code record but no Claude in the
--   foreground" is normal after Claude quits: listed as "exited", never picked.
-- * Fires `User RexBridgeAgentState` with data {block, old, new} on every change of
--   a Claude's shown state. TODO(roadmap): file safety (guarded auto-save) will
--   consume it, so it never has to call Rex itself.

local log = require("rex-bridge.log")
local rex = require("rex-bridge.rex")

---@alias RexBridgeAgentShown "idle"|"working"|"needs you"|"done"|"error"|"unknown"|"exited"|"none"

---@class RexBridgeAgentPlace  where a block sits, from session.view
---@field block_id string
---@field label string
---@field window_id string
---@field tab integer          1-based position of its window (Rex.app tab order)
---@field same_tab boolean     in the window that holds our own block
---@field layer_id string
---@field layer_kind string    "tiled" or "floating"
---@field minimized boolean
---@field focused boolean      focused block of the active window

---@class RexBridgeAgentEntry : RexBridgeAgentPlace
---@field fg table|nil         process.foreground
---@field root table|nil       root program_status record (any app)
---@field children table<string, boolean>  ids of claude-code child records
---@field owner_wait boolean   a record arrived before its owner's process_changed
---@field shown RexBridgeAgentShown  last state reported to listeners
---@field ev_seq integer       event_seq of the last event or fresh read applied (0 = none)
---@field read_failed boolean  the last scan read of this block failed: re-read it

---@class RexBridgeAgentStatus
---@field agent boolean        a Claude runs here, or did (exited)
---@field claude boolean       Claude is the foreground
---@field shown RexBridgeAgentShown
---@field blocked_kind? string permission|question|auth when needs you
---@field reason? string       why the state is unknown
---@field pid? integer
---@field proc_name? string
---@field cwd? string
---@field tasks integer        claude-code child records

---@class RexBridgeAgent : RexBridgeAgentPlace, RexBridgeAgentStatus
---@field name string          label to show (label, else cwd basename)

---@class RexBridgeAgentChange
---@field block string
---@field old RexBridgeAgentShown
---@field new RexBridgeAgentShown

local M = {}

M.TERMINAL_CREATOR = "com.superlogical.terminal"
M.CLAUDE_APP = "claude-code"
-- invalidate_view() waits this long before the scan.
M.VIEW_DEBOUNCE_MS = 150
-- The default label of a new terminal block: not a useful name.
local DEFAULT_LABEL = "shell"

---@type string|nil
local own_block = nil
---@type table<string, RexBridgeAgentEntry>
local entries = {}
---@type string[]  block ids in view order
local order = {}
---@type string|nil
local own_window = nil
---@alias RexBridgeScanWaiter fun(list: RexBridgeAgent[]|nil, err: RexBridgeRexError|nil)

local scanning = false
local scanning_full = false -- the running scan re-reads every block
local rescan_wanted = false -- one more scan after the running one
local rescan_full = false -- ... and it must be a full one
---@type RexBridgeScanWaiter[]  callbacks of the running scan
local scan_waiters = {}
---@type RexBridgeScanWaiter[]  callbacks that wait for the next (full) scan
local pending_waiters = {}
-- Bumped by reset(): a scan that was running then applies nothing.
local epoch = 0
-- Bumped by every event or fresh read applied to an entry (entry.ev_seq). A scan
-- notes it before its block reads start; an entry with a newer ev_seq keeps its
-- state (the scan's read may be older than that event: scan/event race).
local event_seq = 0
---@type uv.uv_timer_t|nil
local debounce_timer = nil
local debounce_full = false
---@type fun(change: RexBridgeAgentChange|nil)[]
local listeners = {}
local scanned_once = false

-- ---------------------------------------------------------------------------
-- Pure rules (unit-tested)
-- ---------------------------------------------------------------------------

---Is this foreground process Claude Code? Never by name: Claude's process name is
---its version string.
---@param fg table|nil  process.foreground
---@return boolean
function M.is_claude_proc(fg)
  if type(fg) ~= "table" then
    return false
  end
  if fg.argv0 == "claude" then
    return true
  end
  if type(fg.invoked_path) == "string" and fg.invoked_path:match("/claude$") then
    return true
  end
  if type(fg.path) == "string" and fg.path:match("/claude/versions/[^/]+$") then
    return true
  end
  return false
end

---@param record table
---@return boolean
local function is_root(record)
  return record.id == nil or record.id == ""
end

---The root record and the claude-code child ids of a program_status reply.
---@param records table[]|nil
---@return table|nil root
---@return table<string, boolean> children
function M.split_records(records)
  local root = nil
  local children = {}
  for _, record in ipairs(records or {}) do
    if type(record) == "table" then
      if is_root(record) then
        root = record
      elseif record.effective_app == M.CLAUDE_APP and type(record.id) == "string" then
        children[record.id] = true
      end
    end
  end
  return root, children
end

---Owner rule: the record's owner pid and name must equal the foreground's.
---@param record table
---@param fg table|nil
---@return boolean ok
---@return string|nil why
function M.owner_matches(record, fg)
  local owner = record.owner
  if type(owner) ~= "table" then
    return false, "status record has no owner"
  end
  if type(fg) ~= "table" then
    return false, "no foreground process"
  end
  if owner.pid ~= fg.pid then
    return false, "status owner is another process"
  end
  if owner.name ~= fg.name then
    return false, "status owner has the same pid but another name"
  end
  return true, nil
end

-- Rex docs: "Treat a value you don't know as 'idle'" (program_status describe).
local SHOWN_BY_STATE = {
  idle = "idle",
  working = "working",
  blocked = "needs you",
  done = "done",
  error = "error",
}

---@param tbl table<string, boolean>
---@return integer
local function count_keys(tbl)
  local n = 0
  for _ in pairs(tbl) do
    n = n + 1
  end
  return n
end

---Derive what to show for one block from its foreground and records.
---@param fg table|nil
---@param root table|nil
---@param children table<string, boolean>|nil
---@return RexBridgeAgentStatus
function M.derive(fg, root, children)
  local claude = M.is_claude_proc(fg)
  local has_claude_record = type(root) == "table" and root.effective_app == M.CLAUDE_APP
  local status = {
    agent = claude or has_claude_record,
    claude = claude,
    shown = "none",
    tasks = count_keys(children or {}),
  }
  if claude then
    status.pid = fg.pid
    status.proc_name = fg.name
    status.cwd = fg.cwd
  end
  if not claude then
    if has_claude_record then
      status.shown = "exited"
    end
    return status
  end
  if not has_claude_record then
    status.shown = "unknown"
    status.reason = "no claude-code status record"
    return status
  end
  local ok, why = M.owner_matches(root, fg)
  if not ok then
    status.shown = "unknown"
    status.reason = why
    return status
  end
  status.shown = SHOWN_BY_STATE[root.state] or "idle"
  if root.state == "blocked" and type(root.kind) == "string" then
    status.blocked_kind = root.kind
  end
  return status
end

---Walk session.view. Detached blocks are not in any
---window, so they are skipped: you cannot see them to press Enter.
---@param view table
---@param own string  our own block id
---@return RexBridgeAgentPlace[] places  terminal blocks other than our own
---@return string|nil own_window
function M.walk_view(view, own)
  local places = {}
  local mine = nil
  local windows = type(view) == "table" and view.windows or nil
  for _, window in ipairs(windows or {}) do
    for _, layer in ipairs(window.layers or {}) do
      for _, block in ipairs(layer.blocks or {}) do
        if block.block_id == own then
          mine = window.window_id
        end
      end
    end
  end
  for tab, window in ipairs(windows or {}) do
    local active = window.window_id == view.active_window_id
    for _, layer in ipairs(window.layers or {}) do
      for _, block in ipairs(layer.blocks or {}) do
        local id = block.block_id
        local terminal = block.creator_name == nil or block.creator_name == M.TERMINAL_CREATOR
        if type(id) == "string" and id ~= own and terminal then
          table.insert(places, {
            block_id = id,
            label = type(block.label) == "string" and block.label or "",
            window_id = window.window_id,
            tab = tab,
            same_tab = mine ~= nil and window.window_id == mine,
            layer_id = layer.layer_id,
            layer_kind = layer.kind,
            minimized = layer.state == "minimized",
            focused = active and window.focused_block_id == id,
          })
        end
      end
    end
  end
  return places, mine
end

---The name to show for a block: its label, else the basename of Claude's cwd.
---@param label string
---@param cwd string|nil
---@return string
function M.display_name(label, cwd)
  if label ~= "" and label ~= DEFAULT_LABEL then
    return label
  end
  if type(cwd) == "string" and cwd ~= "" then
    return vim.fs.basename(cwd)
  end
  return label ~= "" and label or "claude"
end

-- ---------------------------------------------------------------------------
-- Cache and listeners
-- ---------------------------------------------------------------------------

---@param entry RexBridgeAgentEntry
---@return RexBridgeAgent
local function to_agent(entry)
  local status = M.derive(entry.fg, entry.root, entry.children)
  local agent = vim.tbl_extend("force", {}, status, {
    block_id = entry.block_id,
    label = entry.label,
    window_id = entry.window_id,
    tab = entry.tab,
    same_tab = entry.same_tab,
    layer_id = entry.layer_id,
    layer_kind = entry.layer_kind,
    minimized = entry.minimized,
    focused = entry.focused,
  })
  agent.name = M.display_name(entry.label, status.cwd)
  return agent
end

---Fire User RexBridgeAgentState and the listeners. A failing autocmd or listener is
---logged and does not stop the others.
---@param change RexBridgeAgentChange|nil  nil = something changed that is not a state (layout)
local function notify(change)
  if change ~= nil then
    local ok, err = pcall(vim.api.nvim_exec_autocmds, "User", {
      pattern = "RexBridgeAgentState",
      modeline = false,
      data = change,
    })
    if not ok then
      log.error("agents: a User RexBridgeAgentState handler failed", { err = tostring(err) })
    end
  end
  for _, fn in ipairs(listeners) do
    local ok, err = pcall(fn, change)
    if not ok then
      log.error("agents: listener failed", { err = tostring(err) })
    end
  end
end

---Recompute one entry; report a change of its shown state.
---@param entry RexBridgeAgentEntry
---@return boolean changed
local function refresh_entry(entry)
  local shown = M.derive(entry.fg, entry.root, entry.children).shown
  if shown == entry.shown then
    return false
  end
  local old = entry.shown
  entry.shown = shown
  log.debug("agents: state change", { block = entry.block_id, old = old, new = shown })
  notify({ block = entry.block_id, old = old, new = shown })
  return true
end

---Mark an entry as changed by an event or a fresh read (see event_seq).
---@param entry RexBridgeAgentEntry
local function touch(entry)
  event_seq = event_seq + 1
  entry.ev_seq = event_seq
end

---Register a listener, called after any cache change (nil = layout only).
---@param fn fun(change: RexBridgeAgentChange|nil)
function M.subscribe(fn)
  table.insert(listeners, fn)
end

---Forget everything (setup() again, tests).
function M.reset()
  own_block = nil
  entries, order = {}, {}
  own_window = nil
  scanning, scanning_full, rescan_wanted, rescan_full, scanned_once = false, false, false, false, false
  scan_waiters, pending_waiters = {}, {}
  epoch = epoch + 1
  listeners = {}
  if debounce_timer ~= nil and not debounce_timer:is_closing() then
    debounce_timer:stop()
    debounce_timer:close()
  end
  debounce_timer = nil
  debounce_full = false
end

---@param block_id string  $REX_BLOCK
function M.configure(block_id)
  M.reset()
  own_block = block_id
end

---@return string|nil
function M.own_window()
  return own_window
end

---Every known Claude (running or exited), in view order.
---@return RexBridgeAgent[]
function M.list()
  local out = {}
  for _, id in ipairs(order) do
    local entry = entries[id]
    if entry ~= nil then
      local agent = to_agent(entry)
      if agent.agent then
        table.insert(out, agent)
      end
    end
  end
  return out
end

---One cached agent, or nil.
---@param block_id string
---@return RexBridgeAgent|nil
function M.get(block_id)
  local entry = entries[block_id]
  if entry == nil then
    return nil
  end
  local agent = to_agent(entry)
  return agent.agent and agent or nil
end

---Has at least one scan finished?
---@return boolean
function M.scanned()
  return scanned_once
end

-- ---------------------------------------------------------------------------
-- Scan
-- ---------------------------------------------------------------------------

---@param block_id string
---@return RexBridgeCall
local function process_call(block_id)
  return function(cb)
    rex.block(block_id, "process", nil, cb)
  end
end

---@param block_id string
---@return RexBridgeCall
local function status_call(block_id)
  return function(cb)
    rex.block(block_id, "program_status", nil, cb)
  end
end

-- The place fields (session.view) of an entry. A scan always refreshes them.
local PLACE_KEYS =
  { "block_id", "label", "window_id", "tab", "same_tab", "layer_id", "layer_kind", "minimized", "focused" }

---@class RexBridgeScanRead  replies of one block's scan reads
---@field proc unknown|nil
---@field status unknown|nil
---@field err RexBridgeRexError|nil  the first failed read of the block

---Apply one block's scan reads to its entry. A failed read keeps what we knew.
---@param entry RexBridgeAgentEntry
---@param read RexBridgeScanRead
local function apply_read(entry, read)
  if type(read.proc) == "table" then
    entry.fg = type(read.proc.foreground) == "table" and read.proc.foreground or nil
  end
  if type(read.status) == "table" then
    entry.root, entry.children = M.split_records(read.status.records)
  end
  entry.owner_wait = false
  entry.read_failed = read.err ~= nil
  if read.err ~= nil then
    log.debug(
      "agents: scan read failed for a block",
      { block = entry.block_id, code = read.err.code, msg = read.err.msg }
    )
  end
end

---Merge a scan into the cache and report changes. Known blocks keep their entry
---table (an in-flight process re-read still finds it), get fresh place fields, and
---take the scan's reads only when no event reached them after the reads started.
---@param places RexBridgeAgentPlace[]
---@param reads table<string, RexBridgeScanRead>  only the blocks this scan read
---@param started integer  event_seq when the block reads started
local function apply_scan(places, reads, started)
  local new_entries = {}
  local new_order = {}
  for _, place in ipairs(places) do
    local id = place.block_id
    local entry = entries[id]
    if entry == nil then
      entry =
        { fg = nil, root = nil, children = {}, owner_wait = false, shown = "none", ev_seq = 0, read_failed = false }
    end
    for _, key in ipairs(PLACE_KEYS) do
      entry[key] = place[key]
    end
    local read = reads[id]
    if read ~= nil then
      if entry.ev_seq > started then
        -- Scan/event race: an event (or a fresh read) newer than this scan's read
        -- already updated the entry. Events arrive in order, so it is the newer state.
        log.debug("agents: kept the state from a newer event over the scan read", { block = id })
      else
        apply_read(entry, read)
      end
    end
    new_entries[id] = entry
    table.insert(new_order, id)
  end
  local gone = {}
  for id, old in pairs(entries) do
    if new_entries[id] == nil and old.shown ~= "none" then
      table.insert(gone, { block = id, old = old.shown })
    end
  end
  entries, order = new_entries, new_order
  for _, g in ipairs(gone) do
    notify({ block = g.block, old = g.old, new = "none" })
  end
  local any = false
  for _, id in ipairs(order) do
    any = refresh_entry(entries[id]) or any
  end
  if not any and #gone == 0 then
    notify(nil) -- layout may have changed (tab, minimized): redraw what shows it
  end
end

local start_scan -- forward declaration

---End the running scan: start the queued one first (so a waiter that asks for a
---scan joins it), then answer the waiters.
---@param list RexBridgeAgent[]|nil
---@param err RexBridgeRexError|nil
local function finish_scan(list, err)
  scanning, scanning_full = false, false
  local waiters = scan_waiters
  scan_waiters = {}
  if rescan_wanted then
    local full, next_waiters = rescan_full, pending_waiters
    rescan_wanted, rescan_full, pending_waiters = false, false, {}
    start_scan(full, next_waiters)
  end
  for _, cb in ipairs(waiters) do
    cb(list, err)
  end
end

---Which blocks a scan reads: all of them (full), else only blocks not cached yet
---and blocks whose last read failed. Known blocks are kept current by the events.
---@param places RexBridgeAgentPlace[]
---@param full boolean
---@return string[]
local function blocks_to_read(places, full)
  local ids = {}
  for _, place in ipairs(places) do
    local entry = entries[place.block_id]
    if full or entry == nil or entry.read_failed then
      table.insert(ids, place.block_id)
    end
  end
  return ids
end

---@param full boolean
---@param waiters RexBridgeScanWaiter[]
start_scan = function(full, waiters)
  scanning, scanning_full = true, full
  scan_waiters = waiters
  local my_epoch = epoch
  rex.call("session.view", nil, function(view, err)
    if my_epoch ~= epoch then
      return -- reset() meanwhile
    end
    if err ~= nil or type(view) ~= "table" then
      log.warn("agents: session.view failed", { code = err and err.code, msg = err and err.msg })
      finish_scan(nil, err or { code = "bad_json", msg = "session.view returned no object" })
      return
    end
    local places, mine = M.walk_view(view, own_block)
    own_window = mine
    local ids = blocks_to_read(places, full)
    local reads = {}
    local calls = {}
    -- Per-call errors: a block that closed mid-scan must not hide the rest.
    for _, id in ipairs(ids) do
      local read = {}
      reads[id] = read
      table.insert(calls, function(done)
        rex.block(id, "process", nil, function(v, e)
          read.proc, read.err = v, read.err or e
          done(nil, nil)
        end)
      end)
      table.insert(calls, function(done)
        rex.block(id, "program_status", nil, function(v, e)
          read.status, read.err = v, read.err or e
          done(nil, nil)
        end)
      end)
    end
    local started = event_seq
    log.debug("agents: scan", { full = full, blocks = #places, reads = #ids })
    rex.all(calls, function()
      if my_epoch ~= epoch then
        return
      end
      apply_scan(places, reads, started)
      scanned_once = true
      finish_scan(M.list(), nil)
    end)
  end)
end

---Ask for a scan. A full scan re-reads every block; a light one reads session.view
---and only the blocks it does not know. Calls during a
---running scan join it when it is good enough, else wait for the next one; one
---more scan runs after the running one either way.
---@param full boolean
---@param cb RexBridgeScanWaiter|nil
local function request_scan(full, cb)
  if own_block == nil then
    if cb ~= nil then
      -- Callbacks never run inside the call that asked (same rule as rex.lua).
      vim.schedule(function()
        cb(nil, { code = "not_configured", msg = "agents: not configured (Rex features are off)" })
      end)
    end
    return
  end
  if not scanning then
    start_scan(full, cb and { cb } or {})
    return
  end
  rescan_wanted = true
  if full and not scanning_full then
    rescan_full = true
  end
  if cb ~= nil then
    if scanning_full then
      table.insert(scan_waiters, cb)
    else
      table.insert(pending_waiters, cb)
    end
  end
end

---Read the session and every terminal block in it (full scan). cb(list, err) gets
---the Claudes. For callers that need fresh data: the picker, target.resolve, startup.
---@param cb? RexBridgeScanWaiter
function M.scan(cb)
  request_scan(true, cb)
end

---@param full boolean
local function debounce(full)
  if own_block == nil then
    return
  end
  debounce_full = debounce_full or full
  if debounce_timer == nil or debounce_timer:is_closing() then
    debounce_timer = assert(vim.uv.new_timer())
  end
  debounce_timer:stop()
  debounce_timer:start(M.VIEW_DEBOUNCE_MS, 0, function()
    vim.schedule(function()
      local f = debounce_full
      debounce_full = false
      request_scan(f, nil)
    end)
  end)
end

---Layout events (150 ms debounce): a light scan. session.view is read again;
---process/program_status only for blocks not cached yet. Every focus change is a
---layout event, so a full scan here would cost a rex call per block per click.
function M.invalidate_view()
  debounce(false)
end

---After the stream was down or followed another session, events may be missing:
---a full scan (debounced like invalidate_view).
function M.resync()
  debounce(true)
end

-- ---------------------------------------------------------------------------
-- Event handlers (watch.lua dispatch)
-- ---------------------------------------------------------------------------

---Re-read the foreground of a block whose record arrived before its owner's
---process_changed, then show the result.
---@param entry RexBridgeAgentEntry
local function reread_process(entry)
  rex.block(entry.block_id, "process", nil, function(proc, err)
    local current = entries[entry.block_id]
    if current ~= entry then
      return -- replaced by a scan meanwhile
    end
    entry.owner_wait = false
    if err ~= nil then
      log.debug("agents: process re-read failed", { block = entry.block_id, code = err.code, msg = err.msg })
    elseif type(proc) == "table" then
      entry.fg = type(proc.foreground) == "table" and proc.foreground or nil
      touch(entry)
    end
    refresh_entry(entry)
  end)
end

---program_status_changed
---@param block_id string
---@param id string       "" for the root record
---@param record table
---@param reason string|nil
function M.on_status(block_id, id, record, reason)
  local entry = entries[block_id]
  if entry == nil then
    M.invalidate_view() -- a block we have not scanned yet
    return
  end
  touch(entry)
  if id ~= "" then
    if record.effective_app == M.CLAUDE_APP then
      entry.children[id] = true
    end
    return
  end
  entry.root = record
  log.debug("agents: root status", { block = block_id, state = record.state, reason = reason })
  local status = M.derive(entry.fg, entry.root, entry.children)
  if M.is_claude_proc(entry.fg) or record.effective_app == M.CLAUDE_APP then
    local ok = M.owner_matches(record, entry.fg)
    if not ok and type(record.owner) == "table" then
      -- 5.1.4 step 5: keep the shown state; re-read process before marking anything.
      if not entry.owner_wait then
        entry.owner_wait = true
        reread_process(entry)
      end
      return
    end
  end
  if status.shown ~= entry.shown then
    refresh_entry(entry)
  end
end

---program_status_removed
---@param block_id string
---@param ids string[]
---@param reason string|nil  "foreground": the owner left the foreground
function M.on_status_removed(block_id, ids, reason)
  local entry = entries[block_id]
  if entry == nil then
    return
  end
  touch(entry)
  for _, id in ipairs(ids) do
    if id == "" then
      entry.root = nil
    else
      entry.children[id] = nil
    end
  end
  log.debug("agents: status removed", { block = block_id, ids = ids, reason = reason })
  refresh_entry(entry)
end

---process_changed
---@param block_id string
---@param foreground table|nil
function M.on_process(block_id, foreground)
  local entry = entries[block_id]
  if entry == nil then
    M.invalidate_view()
    return
  end
  entry.fg = foreground
  entry.owner_wait = false
  touch(entry)
  refresh_entry(entry)
end

---child_exited / block_closed. Nothing is cleared here: a block can "close" in this
---stream only because its tab moved to another session. The cache is rebuilt
---by a scan; target and held text re-check with fresh calls before clearing.
---@param block_id string
---@param kind string
function M.on_gone(block_id, kind)
  local entry = entries[block_id]
  if entry ~= nil and kind == "child_exited" then
    entry.fg = nil
    touch(entry)
    refresh_entry(entry)
  end
  M.invalidate_view()
end

---Fallback poll while the stream is down: fresh process and
---program_status of one block. cb(true) when both reads worked.
---@param block_id string
---@param cb fun(ok: boolean)
function M.poll_block(block_id, cb)
  rex.all({ process_call(block_id), status_call(block_id) }, function(results, err)
    local entry = entries[block_id]
    if err ~= nil then
      log.debug("agents: poll failed", { block = block_id, code = err.code, msg = err.msg })
      cb(false)
      return
    end
    if entry ~= nil then
      local proc, status = results[1], results[2]
      entry.fg = type(proc) == "table" and type(proc.foreground) == "table" and proc.foreground or nil
      if type(status) == "table" then
        entry.root, entry.children = M.split_records(status.records)
      end
      touch(entry)
      refresh_entry(entry)
    end
    cb(true)
  end)
end

---For tests: the raw entry of a block.
---@param block_id string
---@return RexBridgeAgentEntry|nil
function M._entry(block_id)
  return entries[block_id]
end

return M
