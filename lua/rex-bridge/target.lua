-- rex-bridge.target: the sticky target, i.e. which Claude this Neovim sends to.
--
-- * Persisted in STATE/target-<nvim block uuid>.json, keyed by Neovim's own block
--   uuid only, never by session: a tab can move to another session and its blocks
--   keep their ids.
-- * Kept by block id, never by label: several blocks labelled `claude` can exist in
--   one session (one panel per tab).
-- * Only FRESH Rex calls clear it: validate() (a fresh `process`) or bridge_focus
--   answering "gone" (a fresh session.view inside the action, jump.lua). An event
--   alone (block_closed, child_exited) never clears it: a block "closes" in the old
--   session's stream when its tab moves.
-- * Async answers apply only to the target they were asked about (is_current): the
--   user may pick another target while a call is in flight.

local agents = require("rex-bridge.agents")
local log = require("rex-bridge.log")
local rex = require("rex-bridge.rex")
local state = require("rex-bridge.state")

---@alias RexBridgeTargetHow "auto"|"picked"|"started"

---@class RexBridgeTarget
---@field block_id string
---@field pid integer
---@field proc_name string
---@field label string
---@field cwd string      realpath of Claude's cwd; base for relative paths
---@field how RexBridgeTargetHow
---@field chosen_at integer  os.time() when chosen

---@alias RexBridgeResolveOutcome "ok"|"pick"|"none"|"error"

local M = {}

M.FILE_VERSION = 1

---@type string|nil
local own_block = nil
---@type RexBridgeTarget|nil
local current = nil
local loaded = false

---@return string|nil path
---@return string|nil err
local function file_path()
  if own_block == nil then
    return nil, "target: not configured"
  end
  local uuid, uuid_err = state.block_uuid(own_block)
  if uuid == nil then
    return nil, uuid_err and uuid_err.msg or "bad block id"
  end
  local path, path_err = state.path("target-" .. uuid .. ".json")
  if path == nil then
    return nil, path_err and path_err.msg or "no STATE dir"
  end
  return path, nil
end

---Check a decoded target file. Pure.
---@param value unknown
---@return RexBridgeTarget|nil target
---@return string|nil err
function M.check(value)
  if type(value) ~= "table" then
    return nil, "not an object"
  end
  if value.version ~= M.FILE_VERSION then
    return nil, "unknown version " .. tostring(value.version)
  end
  if type(value.block_id) ~= "string" or not value.block_id:match("^block:[%w%-]+$") then
    return nil, "bad block_id"
  end
  if type(value.pid) ~= "number" or type(value.proc_name) ~= "string" then
    return nil, "bad pid or proc_name"
  end
  local how = value.how
  if how ~= "auto" and how ~= "picked" and how ~= "started" then
    return nil, "bad how"
  end
  return {
    block_id = value.block_id,
    pid = value.pid,
    proc_name = value.proc_name,
    label = type(value.label) == "string" and value.label or "",
    cwd = type(value.cwd) == "string" and value.cwd or "",
    how = how,
    chosen_at = type(value.chosen_at) == "number" and value.chosen_at or 0,
  },
    nil
end

---Read the file once, the first time the target is needed (never at startup).
local function load_once()
  if loaded then
    return
  end
  loaded = true
  local path, path_err = file_path()
  if path == nil then
    log.warn("target: no file path", { err = path_err })
    return
  end
  local value, read_err = state.read_json(path)
  if value == nil then
    if read_err ~= nil and read_err.code ~= "missing" then
      log.warn("target: cannot read the saved target; ignoring it", { err = read_err.msg })
    end
    return
  end
  local target, check_err = M.check(value)
  if target == nil then
    log.warn("target: saved target is invalid; ignoring it", { err = check_err, path = path })
    return
  end
  current = target
end

---@return boolean ok
local function save()
  local path, path_err = file_path()
  if path == nil then
    log.notify("error", "cannot save the target: " .. tostring(path_err))
    return false
  end
  if current == nil then
    local ok, err, errname = vim.uv.fs_unlink(path)
    if not ok and errname ~= "ENOENT" then
      log.notify("error", ("cannot remove %s: %s"):format(path, tostring(err)))
      return false
    end
    return true
  end
  local data = vim.tbl_extend("force", { version = M.FILE_VERSION }, current)
  local ok, err = state.write_json(path, data)
  if not ok then
    log.notify("error", "cannot save the target: " .. (err and err.msg or "unknown error"))
    return false
  end
  return true
end

---@param block_id string  $REX_BLOCK
function M.configure(block_id)
  own_block = block_id
  current = nil
  loaded = false
end

function M.reset()
  own_block = nil
  current = nil
  loaded = false
end

---The current target, or nil. Reads the saved file the first time.
---@return RexBridgeTarget|nil
function M.get()
  if own_block == nil then
    return nil
  end
  load_once()
  return current and vim.deepcopy(current) or nil
end

---realpath of a dir, else the dir itself (Rex reports /private/tmp, not /tmp).
---@param dir string|nil
---@return string
local function realpath(dir)
  if type(dir) ~= "string" or dir == "" then
    return ""
  end
  return vim.uv.fs_realpath(dir) or dir
end

---Set the target to a running Claude from agents.lua.
---@param agent RexBridgeAgent
---@param how RexBridgeTargetHow
---@return boolean ok
function M.set(agent, how)
  if own_block == nil then
    log.notify("error", "target: Rex features are off")
    return false
  end
  if type(agent) ~= "table" or not agent.claude or type(agent.pid) ~= "number" then
    log.notify("error", "target: that pane does not run Claude")
    return false
  end
  loaded = true
  current = {
    block_id = agent.block_id,
    pid = agent.pid,
    proc_name = agent.proc_name or "",
    label = agent.name or agent.label or "",
    cwd = realpath(agent.cwd),
    how = how,
    chosen_at = os.time(),
  }
  log.info("target set", { block = agent.block_id, how = how })
  return save()
end

---Forget the target (and its file).
---@param reason string
function M.clear(reason)
  load_once()
  if current == nil then
    return
  end
  log.info("target cleared", { block = current.block_id, reason = reason })
  current = nil
  save()
end

---Is `t` (a copy taken before an async call) still the current target?
---@param t RexBridgeTarget
---@return boolean
function M.is_current(t)
  return current ~= nil and current.block_id == t.block_id and current.chosen_at == t.chosen_at
end

---Clear the target only if it is still `t` (an async answer about `t`).
---@param t RexBridgeTarget
---@param reason string
---@return boolean cleared
function M.clear_if_current(t, reason)
  load_once()
  if not M.is_current(t) then
    log.debug("target: answer about an older target ignored", { block = t.block_id, reason = reason })
    return false
  end
  M.clear(reason)
  return true
end

---@alias RexBridgeValidity "valid"|"gone"|"not_claude"|"error"

---Classify a fresh `process` reply for the target. Pure.
---@param proc table|nil
---@param err RexBridgeRexError|nil
---@return RexBridgeValidity
---@return table|nil fg  the foreground when valid
function M.classify(proc, err)
  if err ~= nil then
    if err.code == "not_found" or err.code == "target_gone" then
      return "gone", nil
    end
    return "error", nil
  end
  local fg = type(proc) == "table" and proc.foreground or nil
  if not agents.is_claude_proc(fg) then
    return "not_claude", nil
  end
  return "valid", fg
end

---Check the target with a fresh `process` call. cb(target|nil, validity, err).
---"gone" and "not_claude" clear it (with a notify); a new pid in the same block is
---kept and updated; "error" keeps it (a failed call is no proof of anything).
---@param cb fun(target: RexBridgeTarget|nil, validity: RexBridgeValidity|"none", err: RexBridgeRexError|nil)
function M.validate(cb)
  local target = M.get()
  if target == nil then
    vim.schedule(function()
      cb(nil, "none", nil)
    end)
    return
  end
  rex.block(target.block_id, "process", nil, function(proc, err)
    if not M.is_current(target) then
      -- The target changed (or was cleared) while the call was in flight: this
      -- answer is about another pane. Validate what is current now.
      log.debug("target: validation answer for an older target; validating again", { block = target.block_id })
      M.validate(cb)
      return
    end
    local validity, fg = M.classify(proc, err)
    if validity == "gone" then
      M.clear("pane gone: " .. (err and err.code or "?"))
      log.notify("warn", ("%s pane is gone"):format(target.label ~= "" and target.label or "the Claude"))
      cb(nil, validity, err)
      return
    end
    if validity == "not_claude" then
      M.clear("Claude no longer runs in that pane")
      log.notify(
        "warn",
        ("Claude is not running in %s any more"):format(target.label ~= "" and target.label or "that pane")
      )
      cb(nil, validity, nil)
      return
    end
    if validity == "error" then
      log.warn("target: validation call failed; keeping the target", { code = err and err.code, msg = err and err.msg })
      cb(target, validity, err)
      return
    end
    if fg.pid ~= target.pid or fg.name ~= target.proc_name then
      -- Claude restarted in the same block: keep, update pid/cwd.
      current.pid = fg.pid
      current.proc_name = fg.name
      current.cwd = realpath(fg.cwd)
      save()
      target = M.get()
    end
    cb(target, validity, nil)
  end)
end

---Choose a target when none is valid. Pure.
---@param list RexBridgeAgent[]
---@return RexBridgeAgent|nil agent
---@return "this_tab"|"session"|"pick"|"none" why
function M.choose(list)
  local running = {}
  local here = {}
  for _, agent in ipairs(list) do
    if agent.claude then
      table.insert(running, agent)
      if agent.same_tab then
        table.insert(here, agent)
      end
    end
  end
  if #here == 1 then
    return here[1], "this_tab"
  end
  if #running == 1 then
    return running[1], "session"
  end
  if #running >= 2 then
    return nil, "pick"
  end
  return nil, "none"
end

---@class RexBridgeResolveOpts
---@field purpose? "send"|"jump"  for the auto-pick notice; default "send"

---Valid target, or resolve one. cb(target|nil, outcome, err):
---"ok" with a target; "pick" when two or more Claudes run (the caller opens the
---picker); "none" when no Claude runs; "error" with err. TODO(roadmap): a
---"Start Claude" action will offer to start one in the "none" case.
---@param cb fun(target: RexBridgeTarget|nil, outcome: RexBridgeResolveOutcome, err: RexBridgeRexError|nil)
---@param opts? RexBridgeResolveOpts
function M.resolve(cb, opts)
  local purpose = opts and opts.purpose or "send"
  M.validate(function(target, validity, err)
    if target ~= nil and validity == "valid" then
      cb(target, "ok", nil)
      return
    end
    if target ~= nil and validity == "error" then
      cb(nil, "error", err)
      return
    end
    agents.scan(function(list, scan_err)
      if list == nil then
        cb(nil, "error", scan_err)
        return
      end
      local agent, why = M.choose(list)
      if agent == nil then
        cb(nil, why == "pick" and "pick" or "none", nil)
        return
      end
      if not M.set(agent, "auto") then
        cb(nil, "error", { code = "state", msg = "cannot save the target" })
        return
      end
      local where = why == "this_tab" and "only Claude in this tab" or "only Claude in this session"
      -- The exact 5.1.5 text is for sends; a jump sends nothing.
      local fmt = purpose == "send" and "Sending to %s (%s)" or "Target: %s (%s)"
      log.notify("info", fmt:format(agent.name, where))
      cb(M.get(), "ok", nil)
    end)
  end)
end

return M
