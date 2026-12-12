-- rex-bridge.log: the one log helper. All Neovim-side logs go to
-- stdpath("log")/rex-bridge.log through this module; nothing uses print.
--
-- Every function here is safe to call from a luv callback (fast event): file IO uses
-- plain Lua io/uv, and vim.notify is deferred with vim.schedule when needed.

local state = require("rex-bridge.state")

---@alias RexBridgeLogFields table<string, unknown>

local M = {}

---@type table<RexBridgeLogLevel, integer>
M.LEVELS = { debug = 1, info = 2, warn = 3, error = 4 }

---@type table<RexBridgeLogLevel, integer>
local NOTIFY_LEVELS = {
  debug = vim.log.levels.DEBUG,
  info = vim.log.levels.INFO,
  warn = vim.log.levels.WARN,
  error = vim.log.levels.ERROR,
}

-- stdpath() is a vim.fn call and must not run in a fast event, so it is read once here,
-- at require time, which always happens on the main loop.
local STDPATH_LOG = vim.fn.stdpath("log")

---@type RexBridgeLogLevel
local current_level = "info"

---@type string|nil  last error from writing the log file (shown by :checkhealth)
M.last_write_error = nil

local write_error_notified = false

---Forget the last write error and allow one more notify. For tests only.
function M._reset_write_error()
  M.last_write_error = nil
  write_error_notified = false
end

---Path of the log file.
---When $REX_BRIDGE_STATE is set (tests and live test runs), the log goes to
---$REX_BRIDGE_STATE/rex-bridge.log instead, so a test never writes to ~/.local/state.
---@return string
function M.file()
  local override = os.getenv("REX_BRIDGE_STATE")
  if override ~= nil and override ~= "" then
    return override .. "/rex-bridge.log"
  end
  return STDPATH_LOG .. "/rex-bridge.log"
end

---@param level RexBridgeLogLevel
---@return boolean ok
---@return string|nil err
function M.set_level(level)
  if M.LEVELS[level] == nil then
    return false, ("unknown log level %s"):format(vim.inspect(level))
  end
  current_level = level
  return true, nil
end

---@return RexBridgeLogLevel
function M.get_level()
  return current_level
end

---Gotcha: vim.json.encode on Neovim 0.10 escapes every "/" as "\/" (0.11 stopped),
---so paths in the log read "\/Users\/..." and a grep for a path misses them. Both are
---valid JSON; this turns "\/" back into "/". The escape pairs are matched left to
---right, so an escaped backslash ("\\") just before a "/" stays intact. On 0.11+
---there is no "\/" and the text is unchanged.
---@param json string
---@return string
local function unescape_slashes(json)
  return (
    json:gsub("\\(.)", function(escaped)
      if escaped == "/" then
        return "/"
      end
      return "\\" .. escaped
    end)
  )
end

---@param fields RexBridgeLogFields|nil
---@return string
local function encode_fields(fields)
  if fields == nil or next(fields) == nil then
    return ""
  end
  local ok, encoded = pcall(vim.json.encode, fields)
  if ok then
    return " " .. unescape_slashes(encoded)
  end
  -- Fields that JSON cannot hold (functions, userdata) are still written, not dropped.
  return " " .. vim.inspect(fields, { newline = " ", indent = "" })
end

---@param level RexBridgeLogLevel
---@param msg string
---@param fields RexBridgeLogFields|nil
---@return string
function M.format_line(level, msg, fields)
  return ("%s %s %s%s\n"):format(os.date("!%Y-%m-%dT%H:%M:%SZ"), level:upper(), msg, encode_fields(fields))
end

---@param msg string
---@param level integer
local function notify_now_or_later(msg, level)
  if vim.in_fast_event() then
    vim.schedule(function()
      vim.notify(msg, level)
    end)
    return
  end
  vim.notify(msg, level)
end

---Report a failure to write the log. It cannot go to the log itself, so it goes to
---vim.notify once and stays in M.last_write_error for :checkhealth.
---@param err string
local function report_write_error(err)
  M.last_write_error = err
  if write_error_notified then
    return
  end
  write_error_notified = true
  notify_now_or_later("rex-bridge: cannot write log: " .. err, vim.log.levels.ERROR)
end

-- Rotation: when the log is over this size before a line is appended, it is renamed
-- to <path>.1 (replacing an older .1) and a new file is started.
M.MAX_BYTES = 1048576

---The log dir already made this session (skip mkdir_p on every line).
---@type string|nil
local made_dir = nil

---@type string|nil  last error from rotating the log (shown by :checkhealth)
M.last_rotate_error = nil

---Forget the cached log dir. For tests only.
function M._reset_dir_cache()
  made_dir = nil
end

---Create the log dir once per session (per path).
---@param dir string
---@return boolean ok
---@return string|nil err
local function ensure_dir(dir)
  if made_dir == dir then
    return true, nil
  end
  local ok, mkdir_err = state.mkdir_p(dir)
  if not ok then
    return false, mkdir_err or ("cannot create " .. dir)
  end
  made_dir = dir
  return true, nil
end

---Rename a log over MAX_BYTES to <path>.1. A failed rename is not fatal: the line
---goes to the old file, and the failure is recorded once per distinct error.
---@param path string
---@return string|nil note  a line to write first, describing a failed rotation
local function rotate_if_big(path)
  local st = vim.uv.fs_stat(path)
  if st == nil or st.size <= M.MAX_BYTES then
    return nil
  end
  local renamed, rename_err = vim.uv.fs_rename(path, path .. ".1")
  if renamed then
    M.last_rotate_error = nil
    return nil
  end
  local err = tostring(rename_err)
  if M.last_rotate_error == err then
    return nil
  end
  M.last_rotate_error = err
  return M.format_line("warn", "log: cannot rotate the log, appending to it", { path = path, err = err })
end

---@param path string
---@return file*|nil fh
---@return string|nil err
local function open_for_append(path)
  local fh, open_err = io.open(path, "a")
  if fh ~= nil then
    return fh, nil
  end
  -- The dir may have been removed since it was cached: make it again once.
  local dir = vim.fs.dirname(path)
  made_dir = nil
  local ok, dir_err = ensure_dir(dir)
  if not ok then
    return nil, dir_err
  end
  fh, open_err = io.open(path, "a")
  if fh == nil then
    return nil, open_err or ("cannot open " .. path)
  end
  return fh, nil
end

---@param line string
local function append(line)
  local path = M.file()
  local dir = vim.fs.dirname(path)
  local ok, mkdir_err = ensure_dir(dir)
  if not ok then
    report_write_error(mkdir_err or ("cannot create " .. dir))
    return
  end
  local note = rotate_if_big(path)
  local fh, open_err = open_for_append(path)
  if fh == nil then
    report_write_error(open_err or ("cannot open " .. path))
    return
  end
  local wrote, write_err = fh:write((note or "") .. line)
  -- Gotcha: io handles are buffered, so a write error (ENOSPC, EIO) usually shows up
  -- only when close() flushes. Close always runs so the handle is never leaked.
  local closed, close_err = fh:close()
  if not wrote then
    report_write_error(write_err or ("cannot write " .. path))
    return
  end
  if not closed then
    report_write_error(close_err or ("cannot close " .. path))
  end
end

---Write one line if level is at or above the configured level.
---@param level RexBridgeLogLevel
---@param msg string
---@param fields RexBridgeLogFields|nil
function M.write(level, msg, fields)
  local rank = M.LEVELS[level]
  if rank == nil then
    -- A wrong level is a programming error; log it at ERROR rather than lose the message.
    append(M.format_line("error", ("bad log level %s for: %s"):format(vim.inspect(level), msg), fields))
    return
  end
  if rank < M.LEVELS[current_level] then
    return
  end
  append(M.format_line(level, msg, fields))
end

---@param msg string
---@param fields RexBridgeLogFields|nil
function M.debug(msg, fields)
  M.write("debug", msg, fields)
end

---@param msg string
---@param fields RexBridgeLogFields|nil
function M.info(msg, fields)
  M.write("info", msg, fields)
end

---@param msg string
---@param fields RexBridgeLogFields|nil
function M.warn(msg, fields)
  M.write("warn", msg, fields)
end

---@param msg string
---@param fields RexBridgeLogFields|nil
function M.error(msg, fields)
  M.write("error", msg, fields)
end

---Log and show a one-line message to the user. Keep messages to one line: with plain
---vim.notify (no notification plugin), two messages in a row can already raise a
---hit-enter prompt.
---@param level RexBridgeLogLevel
---@param msg string
---@param fields RexBridgeLogFields|nil
function M.notify(level, msg, fields)
  M.write(level, msg, fields)
  local notify_level = NOTIFY_LEVELS[level] or vim.log.levels.ERROR
  notify_now_or_later("rex-bridge: " .. msg, notify_level)
end

return M
