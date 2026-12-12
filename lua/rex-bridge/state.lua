-- rex-bridge.state: the STATE dir, atomic JSON files and cross-process locks
-- (the send lock stops two Neovims typing into the same Claude at once).
--
-- Only vim.uv and pure Lua are used, so every function is safe in a fast event.
-- Nothing here raises for IO problems: each function returns ok/value plus an error
-- table, and the caller decides whether to log, notify or hold.

---@class RexBridgeStateError
---@field code "missing"|"read_failed"|"bad_json"|"encode_failed"|"write_failed"|"io"|"busy"|"not_owner"|"bad_name"|"bad_opts"|"no_state_dir"
---@field msg string

---@class RexBridgeLockOpts
---@field stale_ms integer  a lock older than this is stale and removed (default 5000)

---@class RexBridgeLockInfo
---@field stale_removed boolean  true when a stale lock was removed before taking it

local config = require("rex-bridge.config")

local uv = vim.uv

local M = {}

-- STATE holds sent text (held items) and pane ids: owner-only.
local FILE_MODE = 384 -- 0600
local DIR_MODE = 448 -- 0700

---@type table<string, string>  lock name -> token written into the lock file by this process
local held_tokens = {}

---@param code string
---@param msg string
---@return RexBridgeStateError
local function new_error(code, msg)
  return { code = code, msg = msg }
end

---STATE = $REX_BRIDGE_STATE or $HOME/.local/state/rex-nvim-bridge.
---Not stdpath("state"): the Rex server has no XDG_STATE_HOME and both sides must agree.
---@return string|nil dir
---@return RexBridgeStateError|nil err
function M.dir()
  local override = os.getenv("REX_BRIDGE_STATE")
  if override ~= nil and override ~= "" then
    return override, nil
  end
  local home = os.getenv("HOME")
  if home == nil or home == "" then
    return nil, new_error("no_state_dir", "neither REX_BRIDGE_STATE nor HOME is set")
  end
  return home .. "/.local/state/rex-nvim-bridge", nil
end

---Join path parts under the STATE dir.
---@param ... string
---@return string|nil path
---@return RexBridgeStateError|nil err
function M.path(...)
  local dir, err = M.dir()
  if dir == nil then
    return nil, err
  end
  local parts = { dir }
  for _, part in ipairs({ ... }) do
    table.insert(parts, part)
  end
  return table.concat(parts, "/"), nil
end

---Create dir and its parents. An existing directory is fine.
---@param dir string
---@return boolean ok
---@return string|nil err
function M.mkdir_p(dir)
  local stat = uv.fs_stat(dir)
  if stat ~= nil then
    if stat.type == "directory" then
      return true, nil
    end
    return false, dir .. " exists and is not a directory"
  end
  local parent = vim.fs.dirname(dir)
  if parent ~= nil and parent ~= dir and parent ~= "." and parent ~= "/" then
    local ok, err = M.mkdir_p(parent)
    if not ok then
      return false, err
    end
  end
  local made, mkdir_err, errname = uv.fs_mkdir(dir, DIR_MODE)
  -- EEXIST: another process created it between the stat and the mkdir.
  if not made and errname ~= "EEXIST" then
    return false, mkdir_err or ("cannot create " .. dir)
  end
  return true, nil
end

---Strip the "block:" prefix from a Rex block id. Files are keyed by block uuid only,
---never by session (a tab can move to another session). The result is checked so it can never escape the STATE dir.
---@param block_id string
---@return string|nil uuid
---@return RexBridgeStateError|nil err
function M.block_uuid(block_id)
  if type(block_id) ~= "string" then
    return nil, new_error("bad_name", "block id must be a string, got " .. type(block_id))
  end
  local uuid = block_id:match("^block:(.+)$") or block_id
  if not uuid:match("^[%w%-]+$") then
    return nil, new_error("bad_name", "not a block id: " .. block_id)
  end
  return uuid, nil
end

---@param fd integer
---@param data string
---@return boolean ok
---@return string|nil err
local function write_all(fd, data)
  local offset = 0
  while offset < #data do
    local n, err = uv.fs_write(fd, data:sub(offset + 1), offset)
    if n == nil then
      return false, err
    end
    if n == 0 then
      return false, "write returned 0 bytes"
    end
    offset = offset + n
  end
  return true, nil
end

---A tmp name next to path that no other writer uses: <path>.tmp.<pid>.<hrtime>.
---@param path string
---@return string
local function tmp_name(path)
  return ("%s.tmp.%d.%d"):format(path, uv.os_getpid(), uv.hrtime())
end

---@param tmp string
---@return string  "" or "; also could not remove tmp: <err>"
local function remove_tmp(tmp)
  local unlinked, unlink_err = uv.fs_unlink(tmp)
  if unlinked then
    return ""
  end
  return "; also could not remove tmp: " .. tostring(unlink_err)
end

---Write a string to a unique tmp file, then rename it over path. A reader sees either
---the old or the new file. The tmp file is created with "wx" (O_CREAT|O_EXCL), so a
---file or symlink already at that name is never opened or followed.
---@param path string
---@param data string
---@return boolean ok
---@return RexBridgeStateError|nil err
function M.write_atomic(path, data)
  local dir_ok, dir_err = M.mkdir_p(vim.fs.dirname(path))
  if not dir_ok then
    return false, new_error("write_failed", dir_err or "cannot create parent dir")
  end
  local tmp = tmp_name(path)
  local fd, open_err = uv.fs_open(tmp, "wx", FILE_MODE)
  if fd == nil then
    -- Nothing was created (EEXIST included), so there is no tmp to remove.
    return false, new_error("write_failed", ("open %s: %s"):format(tmp, tostring(open_err)))
  end
  local wrote, write_err = write_all(fd, data)
  local closed, close_err = uv.fs_close(fd)
  if not wrote or not closed then
    local reason = write_err or close_err
    return false, new_error("write_failed", ("write %s: %s%s"):format(tmp, tostring(reason), remove_tmp(tmp)))
  end
  local renamed, rename_err = uv.fs_rename(tmp, path)
  if not renamed then
    return false, new_error("write_failed", ("rename %s: %s%s"):format(tmp, tostring(rename_err), remove_tmp(tmp)))
  end
  return true, nil
end

---Encode value as JSON and write it atomically.
---Gotcha: an empty Lua table encodes as `[]`; pass vim.empty_dict() for `{}`.
---@param path string
---@param value unknown
---@return boolean ok
---@return RexBridgeStateError|nil err
function M.write_json(path, value)
  local ok, encoded = pcall(vim.json.encode, value)
  if not ok then
    return false, new_error("encode_failed", tostring(encoded))
  end
  return M.write_atomic(path, encoded)
end

---Read a whole file.
---@param path string
---@return string|nil data
---@return RexBridgeStateError|nil err  code "missing" when the file does not exist
function M.read_file(path)
  local fd, open_err, errname = uv.fs_open(path, "r", FILE_MODE)
  if fd == nil then
    if errname == "ENOENT" then
      return nil, new_error("missing", path .. " does not exist")
    end
    return nil, new_error("read_failed", ("open %s: %s"):format(path, tostring(open_err)))
  end
  local stat, stat_err = uv.fs_fstat(fd)
  if stat == nil then
    local _, close_err = uv.fs_close(fd)
    local extra = close_err and ("; close: " .. tostring(close_err)) or ""
    return nil, new_error("read_failed", ("stat %s: %s%s"):format(path, tostring(stat_err), extra))
  end
  local data, read_err = uv.fs_read(fd, stat.size, 0)
  local closed, close_err = uv.fs_close(fd)
  if data == nil then
    return nil, new_error("read_failed", ("read %s: %s"):format(path, tostring(read_err)))
  end
  if not closed then
    return nil, new_error("read_failed", ("close %s: %s"):format(path, tostring(close_err)))
  end
  return data, nil
end

---Read and decode a JSON file. JSON null becomes Lua nil (not vim.NIL).
---@param path string
---@return unknown|nil value
---@return RexBridgeStateError|nil err  "missing", "read_failed" or "bad_json"
function M.read_json(path)
  local data, read_err = M.read_file(path)
  if data == nil then
    return nil, read_err
  end
  local ok, value = pcall(vim.json.decode, data, { luanil = { object = true, array = true } })
  if not ok then
    return nil, new_error("bad_json", ("%s: %s"):format(path, tostring(value)))
  end
  return value, nil
end

---Wall-clock milliseconds, comparable with file mtimes.
---@return number
function M.now_ms()
  local t = uv.clock_gettime("realtime")
  return t.sec * 1000 + t.nsec / 1e6
end

---@param name string
---@return string|nil path
---@return RexBridgeStateError|nil err
local function lock_path(name)
  if type(name) ~= "string" or not name:match("^[%w%-_.]+$") or name:match("^%.") then
    return nil, new_error("bad_name", "bad lock name: " .. vim.inspect(name))
  end
  return M.path("locks", name)
end

---@param path string
---@return number|nil age_ms
---@return string|nil errname  "ENOENT" when the file is gone
local function file_age_ms(path)
  local stat, _, errname = uv.fs_stat(path)
  if stat == nil then
    return nil, errname
  end
  local mtime_ms = stat.mtime.sec * 1000 + stat.mtime.nsec / 1e6
  return M.now_ms() - mtime_ms, nil
end

---@param path string
---@param token string
---@return boolean created
---@return RexBridgeStateError|nil err  nil with created=false means the file exists
local function try_create_lock(path, token)
  local fd, open_err, errname = uv.fs_open(path, "wx", FILE_MODE)
  if fd == nil then
    if errname == "EEXIST" then
      return false, nil
    end
    return false, new_error("io", ("open %s: %s"):format(path, tostring(open_err)))
  end
  local wrote, write_err = write_all(fd, token)
  local closed, close_err = uv.fs_close(fd)
  if not wrote or not closed then
    local unlinked, unlink_err = uv.fs_unlink(path)
    local extra = unlinked and "" or ("; also could not remove it: " .. tostring(unlink_err))
    return false, new_error("io", ("write %s: %s%s"):format(path, tostring(write_err or close_err), extra))
  end
  return true, nil
end

---@param opts RexBridgeLockOpts|nil
---@return integer|nil stale_ms
---@return RexBridgeStateError|nil err
local function lock_stale_ms(opts)
  if opts == nil then
    return config.defaults.lock_stale_ms, nil
  end
  if type(opts) ~= "table" then
    return nil, new_error("bad_opts", "lock opts must be a table, got " .. type(opts))
  end
  local stale_ms = opts.stale_ms
  if type(stale_ms) ~= "number" or stale_ms <= 0 or stale_ms ~= stale_ms or stale_ms == math.huge then
    return nil,
      new_error("bad_opts", "lock opts.stale_ms must be a positive finite number, got " .. vim.inspect(stale_ms))
  end
  return stale_ms, nil
end

---Try once to take STATE/locks/<name>. Never waits: the caller
---retries (send.lua retries every 100 ms). A lock older than opts.stale_ms is removed.
---@param name string  usually a target block uuid
---@param opts RexBridgeLockOpts|nil  nil uses config.defaults.lock_stale_ms
---@return boolean ok
---@return RexBridgeStateError|nil err  code "busy" when another holder has it
---@return RexBridgeLockInfo|nil info
function M.lock_acquire(name, opts)
  local stale_ms, opts_err = lock_stale_ms(opts)
  if stale_ms == nil then
    return false, opts_err, nil
  end
  local path, path_err = lock_path(name)
  if path == nil then
    return false, path_err, nil
  end
  local dir_ok, dir_err = M.mkdir_p(vim.fs.dirname(path))
  if not dir_ok then
    return false, new_error("io", dir_err or "cannot create locks dir"), nil
  end

  local token = ("%d:%d"):format(uv.os_getpid(), uv.hrtime())
  local stale_removed = false
  -- Two attempts: the second runs only after a stale lock was removed, or after the
  -- holder released between our open and our stat.
  for _ = 1, 2 do
    local created, create_err = try_create_lock(path, token)
    if created then
      held_tokens[name] = token
      return true, nil, { stale_removed = stale_removed }
    end
    if create_err ~= nil then
      return false, create_err, nil
    end
    local age, stat_errname = file_age_ms(path)
    if age == nil and stat_errname ~= "ENOENT" then
      return false, new_error("io", ("stat %s: %s"):format(path, tostring(stat_errname))), nil
    end
    if age ~= nil then
      if age <= stale_ms then
        return false, new_error("busy", ("lock %s is held (age %d ms)"):format(name, math.floor(age))), nil
      end
      -- Gotcha: two processes can both see the same stale lock; the second unlink could
      -- remove the first one's fresh lock. The window is a few microseconds, and the lock
      -- only orders GA typing into one Claude (Enter is never sent), so it is accepted.
      local unlinked, unlink_err, unlink_errname = uv.fs_unlink(path)
      if not unlinked and unlink_errname ~= "ENOENT" then
        return false, new_error("io", ("remove stale %s: %s"):format(path, tostring(unlink_err))), nil
      end
      stale_removed = true
    end
  end
  return false, new_error("busy", ("lock %s was taken by another process"):format(name)), nil
end

---Release a lock this process holds. A lock taken over by someone else (ours went
---stale) is left alone and reported as "not_owner".
---@param name string
---@return boolean ok
---@return RexBridgeStateError|nil err
function M.lock_release(name)
  local path, path_err = lock_path(name)
  if path == nil then
    return false, path_err
  end
  local token = held_tokens[name]
  if token == nil then
    return false, new_error("not_owner", ("lock %s is not held by this process"):format(name))
  end
  held_tokens[name] = nil
  local content, read_err = M.read_file(path)
  if content == nil then
    if read_err ~= nil and read_err.code == "missing" then
      -- Ours went stale, another process removed it, took it and released it already.
      return false, new_error("not_owner", ("lock %s is gone; it was taken over and released"):format(name))
    end
    return false, read_err
  end
  if content ~= token then
    return false, new_error("not_owner", ("lock %s was taken over by another process"):format(name))
  end
  local unlinked, unlink_err = uv.fs_unlink(path)
  if not unlinked then
    return false, new_error("io", ("remove %s: %s"):format(path, tostring(unlink_err)))
  end
  return true, nil
end

---Check that this process still owns STATE/locks/<name> and refresh its mtime, so a
---long send (each Rex call may take up to 5.5 s) is not taken over as stale by a
---waiting Neovim. Call it before every write into the target. The owner check and the touch are two steps: a takeover between them is
---caught by the next check (the window is microseconds, the next check is before the
---next write).
---@param name string
---@return boolean ok
---@return RexBridgeStateError|nil err  "not_owner" when the lock is gone or someone else's
function M.lock_touch(name)
  local path, path_err = lock_path(name)
  if path == nil then
    return false, path_err
  end
  local token = held_tokens[name]
  if token == nil then
    return false, new_error("not_owner", ("lock %s is not held by this process"):format(name))
  end
  local content, read_err = M.read_file(path)
  if content == nil then
    if read_err ~= nil and read_err.code == "missing" then
      return false, new_error("not_owner", ("lock %s is gone; another process took it over"):format(name))
    end
    return false, read_err
  end
  if content ~= token then
    return false, new_error("not_owner", ("lock %s was taken over by another process"):format(name))
  end
  local now = M.now_ms() / 1000
  local touched, touch_err = uv.fs_utime(path, now, now)
  if not touched then
    return false, new_error("io", ("touch %s: %s"):format(path, tostring(touch_err)))
  end
  return true, nil
end

-- ---------------------------------------------------------------------------
-- Cleanup of old per-pane files
-- ---------------------------------------------------------------------------

---@class RexBridgeCleanupOpts
---@field max_age_days? number  files older than this are removed (default 14)

M.CLEANUP_MAX_AGE_DAYS = 14

-- Per-pane files in the STATE dir itself: the sticky target, held text (and its
-- claimed copy), and tmp files left behind by a crash during write_atomic. Each
-- pattern is anchored, so nothing else in STATE (locks/, rex.log, rex-state.json, the
-- log file) can match.
local CLEANUP_PATTERNS = {
  "^target%-[%w%-]+%.json$",
  "^target%-[%w%-]+%.json%.tmp%.%d+%.%d+$",
  "^held%-[%w%-]+%.json$",
  "^held%-[%w%-]+%.json%.claimed$",
  "^held%-[%w%-]+%.json%.tmp%.%d+%.%d+$",
}

---@param name string
---@return boolean
local function is_cleanup_candidate(name)
  for _, pattern in ipairs(CLEANUP_PATTERNS) do
    if name:match(pattern) then
      return true
    end
  end
  return false
end

---@param opts RexBridgeCleanupOpts|nil
---@return number|nil max_age_ms
---@return RexBridgeStateError|nil err
local function cleanup_max_age_ms(opts)
  if opts == nil then
    return M.CLEANUP_MAX_AGE_DAYS * 86400 * 1000, nil
  end
  if type(opts) ~= "table" then
    return nil, new_error("bad_opts", "cleanup opts must be a table, got " .. type(opts))
  end
  local days = opts.max_age_days
  if days == nil then
    days = M.CLEANUP_MAX_AGE_DAYS
  end
  if type(days) ~= "number" or days <= 0 or days ~= days or days == math.huge then
    return nil,
      new_error("bad_opts", "cleanup opts.max_age_days must be a positive finite number, got " .. vim.inspect(days))
  end
  return days * 86400 * 1000, nil
end

---Remove one candidate when it is a regular file older than max_age_ms.
---lstat, not stat: a symlink is never followed and never removed.
---@param path string
---@param max_age_ms number
---@return boolean removed
---@return string|nil err
local function remove_if_stale(path, max_age_ms)
  local st, lstat_err, lstat_errname = uv.fs_lstat(path)
  if st == nil then
    if lstat_errname == "ENOENT" then
      return false, nil -- removed by another process since the scan
    end
    return false, ("lstat %s: %s"):format(path, tostring(lstat_err))
  end
  if st.type ~= "file" then
    return false, nil
  end
  local mtime_ms = st.mtime.sec * 1000 + st.mtime.nsec / 1e6
  if M.now_ms() - mtime_ms <= max_age_ms then
    return false, nil
  end
  local unlinked, unlink_err, unlink_errname = uv.fs_unlink(path)
  if not unlinked then
    if unlink_errname == "ENOENT" then
      return false, nil
    end
    return false, ("remove %s: %s"):format(path, tostring(unlink_err))
  end
  return true, nil
end

---Delete old target-*.json and held-* files from the STATE dir (not its subdirs).
---Synchronous; meant to run deferred after setup. A missing STATE dir is not an error.
---Files that cannot be checked or removed are skipped; the first such problem is
---returned as err together with the count of files that were removed.
---@param opts? RexBridgeCleanupOpts
---@return integer|nil removed  nil only when the scan could not start
---@return RexBridgeStateError|nil err
function M.cleanup_stale(opts)
  local max_age_ms, opts_err = cleanup_max_age_ms(opts)
  if max_age_ms == nil then
    return nil, opts_err
  end
  local dir, dir_err = M.dir()
  if dir == nil then
    return nil, dir_err
  end
  local handle, scan_err, scan_errname = uv.fs_scandir(dir)
  if handle == nil then
    if scan_errname == "ENOENT" then
      return 0, nil
    end
    return nil, new_error("io", ("scan %s: %s"):format(dir, tostring(scan_err)))
  end
  local removed = 0
  ---@type string|nil
  local first_err = nil
  while true do
    local name, next_err = uv.fs_scandir_next(handle)
    if name == nil then
      if next_err ~= nil then
        first_err = first_err or ("scan %s: %s"):format(dir, tostring(next_err))
      end
      break
    end
    if is_cleanup_candidate(name) then
      local ok, err = remove_if_stale(dir .. "/" .. name, max_age_ms)
      if ok then
        removed = removed + 1
      elseif err ~= nil then
        first_err = first_err or err
      end
    end
  end
  if first_err ~= nil then
    return removed, new_error("io", first_err)
  end
  return removed, nil
end

return M
