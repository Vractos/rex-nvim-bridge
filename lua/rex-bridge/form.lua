-- rex-bridge.form: what to send, and in which form.
--
-- Two halves:
-- * PURE rules and builders (rule, render, fence, display_path, ...), unit-tested
--   without a buffer.
-- * The capture at keypress (capture_*), the disk check and the flush (an unsaved
--   buffer sent as a reference is written first). They read the buffer
--   synchronously; nothing here calls Rex.
--
-- disk_state() and flush() are plain-Neovim versions. TODO(roadmap): a file-safety
-- layer (a per-buffer disk record of stat + hash, and a guard that decides when a
-- write is safe and never prompts) will replace them.
-- Until then flush() is a plain `:write` (never `:write!`): when the file changed on
-- disk since Neovim read it, Neovim asks "The file has been changed since reading
-- it!!! Do you really want to write to it (y/n)?"; answered n, the buffer stays
-- modified and the send falls back to exact text "(unsaved, file changed on disk)".

local log = require("rex-bridge.log")

---@alias RexBridgeDiskState "same"|"changed"|"deleted"|"unknown"
---@alias RexBridgeCaptureKind "selection"|"file"|"line"
---@alias RexBridgeFormName "ref"|"file_ref"|"inline"|"snippet"|"error"

---@class RexBridgeCapture  what the key captured, synchronously, at keypress
---@field kind RexBridgeCaptureKind  selection (x mode), file (n <leader>aa), line (n <leader>at)
---@field vmode? string       "v", "V" or "\22" (CTRL-V) for a selection
---@field force_text boolean  <leader>at: always exact text
---@field buf integer
---@field is_file boolean     buftype "" and the buffer has a name
---@field path? string        absolute path (realpath when the file exists)
---@field label string        name for headers when not a file ("[No Name]", "terminal", ...)
---@field l1 integer          first line (1-based)
---@field l2 integer          last line
---@field line_count integer  lines in the buffer
---@field lines string[]      the exact text (selection region, or the current line)
---@field filetype string
---@field modified boolean
---@field disk? RexBridgeDiskState
---@field flush? "ok"|"failed"  set after flush()
---@field flush_reason? string  "conflict" or why the write failed
---@field tick? integer       changedtick at capture
---@field covers_all? boolean the selection is the whole buffer (V: lines 1..$; v: every character)

---@class RexBridgeFormRule  the outcome of rule()
---@field form RexBridgeFormName
---@field flush? boolean   write the buffer first, then ask rule() again
---@field prefix? string   header prefix for exact text: "(unsaved)", ...
---@field notify? string   tell the user (e.g. the file changed on disk)
---@field msg? string      for form == "error"

---@class RexBridgeRenderCtx
---@field cwd string           realpath of Claude's cwd ("" when unknown)
---@field home string          $HOME
---@field ref_style RexBridgeRefStyle

local M = {}

M.INLINE_MAX = 120 -- charwise, one line, ≤ 120 chars, no backtick -> inline
M.CONFIRM_LINES = 1500 -- over 1,500 lines or 200 KB: confirm first
M.CONFIRM_BYTES = 200 * 1024
M.DISK_MAX_BYTES = 4 * 1024 * 1024 -- larger files: disk state "unknown" (not read at keypress)

M.PREFIX_UNSAVED = "(unsaved)"
M.PREFIX_UNSAVED_CONFLICT = "(unsaved, file changed on disk)"
M.PREFIX_DISK_CHANGED = "(as shown in Neovim; file changed on disk)"

local LANG = { typescriptreact = "tsx", javascriptreact = "jsx", sh = "bash" }

-- ---------------------------------------------------------------------------
-- Pure builders
-- ---------------------------------------------------------------------------

---Fence language from 'filetype'. Pure.
---@param filetype string|nil
---@return string
function M.lang(filetype)
  if type(filetype) ~= "string" then
    return ""
  end
  return LANG[filetype] or filetype
end

---Fence = max(3, longest backtick run + 1) backticks. Pure.
---@param text string
---@return string
function M.fence(text)
  local longest = 0
  for run in text:gmatch("`+") do
    longest = math.max(longest, #run)
  end
  return string.rep("`", math.max(3, longest + 1))
end

---Is `path` inside `dir` (or equal)? Plain string compare on normalized paths. Pure.
---@param dir string
---@param path string
---@return boolean
local function inside(dir, path)
  if dir == "" then
    return false
  end
  if dir == "/" then
    return path:sub(1, 1) == "/"
  end
  return path == dir or path:sub(1, #dir + 1) == dir .. "/"
end

---A path as Claude should read it: relative to Claude's cwd, else `~/…` under
---$HOME, else absolute. Both sides must already be real
---paths (Rex reports /private/tmp, not /tmp). Pure.
---@param abs string
---@param cwd string
---@param home string
---@return string
function M.display_path(abs, cwd, home)
  if cwd ~= "" and inside(cwd, abs) and abs ~= cwd then
    if cwd == "/" then
      return abs:sub(2)
    end
    return abs:sub(#cwd + 2)
  end
  if home ~= "" and home ~= "/" and inside(home, abs) and abs ~= home then
    return "~" .. abs:sub(#home + 1)
  end
  return abs
end

---Payload start rule: the first character must be one of [A-Za-z0-9@._`[(]; else
---"File " goes first. `/` and `!` can switch Claude's input mode at an empty prompt
---(documented for typing; for a paste not yet checked against a real Claude Code).
---Pure.
---@param payload string
---@return string
function M.start_rule(payload)
  local c = payload:sub(1, 1)
  if c:match("^[%w@%._`%[%(]$") then
    return payload
  end
  return "File " .. payload
end

---"41-45", or "41" for one line. Pure.
---@param l1 integer
---@param l2 integer
---@return string
function M.range(l1, l2)
  if l1 == l2 then
    return tostring(l1)
  end
  return ("%d-%d"):format(l1, l2)
end

---A reference to lines of a file, in the configured ref style. Pure.
---A path with whitespace cannot be an @-mention (it would end at the
---space), so it uses the plain `path:41-45` form.
---@param path string    display path
---@param l1 integer|nil  nil for a whole-file ref
---@param l2 integer|nil
---@param style RexBridgeRefStyle
---@return string
function M.ref(path, l1, l2, style)
  if path:find("%s") then
    style = "plain"
  end
  if l1 == nil or l2 == nil then
    if style == "plain" then
      return path .. "\n"
    end
    return "@" .. path .. "\n"
  end
  if style == "at_file_plus_lines" then
    local word = l1 == l2 and "line" or "lines"
    return ("@%s (%s %s)\n"):format(path, word, M.range(l1, l2))
  end
  if style == "plain" then
    return ("%s:%s\n"):format(path, M.range(l1, l2))
  end
  return ("@%s#%s\n"):format(path, M.range(l1, l2))
end

---Header of exact text: "[prefix ]where:41-45". Pure.
---@param prefix string|nil
---@param where string
---@param l1 integer
---@param l2 integer
---@return string
function M.header(prefix, where, l1, l2)
  local h = ("%s:%s"):format(where, M.range(l1, l2))
  if prefix ~= nil and prefix ~= "" then
    return prefix .. " " .. h
  end
  return h
end

---Exact text in a fenced block. Pure.
---@param header string
---@param lines string[]
---@param filetype string|nil
---@return string
function M.snippet(header, lines, filetype)
  local body = table.concat(lines, "\n")
  local fence = M.fence(body)
  return ("%s\n%s%s\n%s\n%s\n"):format(header, fence, M.lang(filetype), body, fence)
end

---One short piece of one line: ``where:41 `text` ``. Pure.
---@param header string
---@param text string
---@return string
function M.inline(header, text)
  return ("%s `%s`\n"):format(header, text)
end

---Does the text need a confirm before sending (over 1,500 lines or 200 KB)? Pure.
---@param text string
---@return boolean
function M.too_big(text)
  if #text > M.CONFIRM_BYTES then
    return true
  end
  local _, newlines = text:gsub("\n", "")
  return newlines > M.CONFIRM_LINES
end

---Header prefix for exact text of a file buffer, from its state. Pure.
---@param cap RexBridgeCapture
---@return string|nil
local function state_prefix(cap)
  if not cap.is_file then
    return nil
  end
  if cap.modified then
    if cap.flush_reason == "conflict" then
      return M.PREFIX_UNSAVED_CONFLICT
    end
    return M.PREFIX_UNSAVED
  end
  if cap.disk == "changed" or cap.disk == "deleted" then
    return M.PREFIX_DISK_CHANGED
  end
  return nil
end

---@param cap RexBridgeCapture
---@return boolean
local function inline_fits(cap)
  if cap.vmode ~= "v" or cap.l1 ~= cap.l2 or #cap.lines ~= 1 then
    return false
  end
  local text = cap.lines[1]
  return text ~= "" and vim.fn.strchars(text) <= M.INLINE_MAX and not text:find("`", 1, true)
end

---The form rules, first match wins. Pure.
---When it answers { flush = true }, the caller writes the buffer (flush), sets
---cap.flush / cap.flush_reason / cap.modified / cap.disk, and asks again.
---@param cap RexBridgeCapture
---@return RexBridgeFormRule
function M.rule(cap)
  local disk_note = "the file changed on disk since Neovim read it"
  if cap.force_text then
    local prefix = state_prefix(cap)
    return { form = "snippet", prefix = prefix }
  end
  if cap.kind == "file" then
    if not cap.is_file then
      return {
        form = "error",
        msg = "this buffer is not a file: select lines and press <leader>aa, or <leader>at for the current line",
      }
    end
    if cap.modified then
      if cap.flush == nil then
        return { form = "file_ref", flush = true }
      end
      if cap.flush_reason == "conflict" then
        return { form = "error", msg = disk_note .. " and the write was declined: nothing sent" }
      end
      return { form = "error", msg = ("could not write the file (%s): nothing sent"):format(cap.flush_reason or "?") }
    end
    if cap.disk == "deleted" then
      return { form = "error", msg = "the file is gone from disk: nothing sent" }
    end
    if cap.disk == "changed" then
      return { form = "file_ref", notify = disk_note .. "; Claude reads the disk version" }
    end
    return { form = "file_ref" }
  end
  -- A selection.
  if cap.vmode == "V" and cap.is_file then
    if cap.modified then
      if cap.flush == nil then
        return { form = "ref", flush = true }
      end
      local rule = { form = "snippet", prefix = state_prefix(cap) }
      if cap.flush_reason == "conflict" then
        rule.notify = disk_note .. "; sent the text as shown in Neovim"
      end
      return rule
    end
    if cap.disk == "changed" or cap.disk == "deleted" then
      return {
        form = "snippet",
        prefix = M.PREFIX_DISK_CHANGED,
        notify = disk_note .. "; sent the text as shown in Neovim",
      }
    end
    if cap.l1 == 1 and cap.l2 == cap.line_count then
      return { form = "file_ref" }
    end
    return { form = "ref" }
  end
  -- Selection covers 1..$ of a saved, same file: also for a charwise selection of every
  -- character (ggvG$), which is the whole file just the same.
  if cap.vmode == "v" and cap.is_file and cap.covers_all and not cap.modified and cap.disk == "same" then
    return { form = "file_ref" }
  end
  if inline_fits(cap) then
    return { form = "inline", prefix = state_prefix(cap) }
  end
  return { form = "snippet", prefix = state_prefix(cap) }
end

---Build the payload text. Pure. Every payload ends with "\n" and obeys the start rule.
---@param cap RexBridgeCapture
---@param rule RexBridgeFormRule
---@param ctx RexBridgeRenderCtx
---@return string|nil payload
---@return string|nil err
function M.render(cap, rule, ctx)
  local where = cap.label
  if cap.is_file and cap.path ~= nil then
    where = M.display_path(cap.path, ctx.cwd, ctx.home)
  end
  local text
  if rule.form == "ref" then
    text = M.ref(where, cap.l1, cap.l2, ctx.ref_style)
  elseif rule.form == "file_ref" then
    text = M.ref(where, nil, nil, ctx.ref_style)
  elseif rule.form == "inline" then
    text = M.inline(M.header(rule.prefix, where, cap.l1, cap.l2), cap.lines[1])
  elseif rule.form == "snippet" then
    text = M.snippet(M.header(rule.prefix, where, cap.l1, cap.l2), cap.lines, cap.filetype)
  else
    return nil, rule.msg or ("cannot render form " .. tostring(rule.form))
  end
  return M.start_rule(text), nil
end

---A short description for messages: the first line of the payload, cut. Pure.
---@param payload string
---@return string
function M.summary(payload)
  local first = payload:match("^[^\n]*") or ""
  if vim.fn.strchars(first) > 60 then
    first = vim.fn.strcharpart(first, 0, 57) .. "..."
  end
  return first
end

-- ---------------------------------------------------------------------------
-- Disk state and flush (plain-Neovim versions, see the header)
-- ---------------------------------------------------------------------------

---The buffer's text as Neovim would write it, with and without the final EOL.
---@param buf integer
---@return string|nil with_eol
---@return string|nil without_eol
local function buffer_bytes(buf)
  local fenc = vim.bo[buf].fileencoding
  if fenc ~= "" and fenc ~= "utf-8" then
    return nil, nil -- the disk bytes would be another encoding
  end
  local nl = vim.bo[buf].fileformat == "dos" and "\r\n" or (vim.bo[buf].fileformat == "mac" and "\r" or "\n")
  local body = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), nl)
  if vim.bo[buf].bomb then
    body = "\239\187\191" .. body
  end
  return body .. nl, body
end

---Does the file on disk hold what the (unmodified) buffer shows? TODO(roadmap): the
---file-safety layer's disk record (stat + hash) will replace this.
---Compares the disk bytes with the buffer text (files under 4 MB).
---@param buf integer
---@return RexBridgeDiskState
function M.disk_state(buf)
  local path = vim.api.nvim_buf_get_name(buf)
  if path == "" then
    return "unknown"
  end
  local st, _, errname = vim.uv.fs_stat(path)
  if st == nil then
    if errname == "ENOENT" then
      return "deleted"
    end
    return "unknown"
  end
  if st.type ~= "file" or st.size > M.DISK_MAX_BYTES then
    return "unknown"
  end
  local fh = io.open(path, "rb")
  if fh == nil then
    return "unknown"
  end
  local data = fh:read("*a")
  fh:close()
  if data == nil then
    return "unknown"
  end
  local with_eol, without_eol = buffer_bytes(buf)
  if with_eol == nil then
    return "unknown"
  end
  -- Lenient on the final EOL only ('eol'/'fixeol' interplay); line numbers agree.
  if data == with_eol or data == without_eol then
    return "same"
  end
  return "changed"
end

---Write the buffer before a reference. TODO(roadmap): a flush through the
---file-safety layer's guard, which never asks, will replace this. Success is
---decided by the buffer state AFTER the write, not by pcall: a declined native
---prompt returns ok from pcall and still fires BufWritePost (checked in headless
---Neovim).
---@param buf integer
---@return boolean ok
---@return string|nil reason  why not: "conflict" (the file changed on disk and the
---                           write was declined), or what failed
---@return boolean reflowed   the write changed the buffer text (a BufWritePre formatter)
function M.flush(buf)
  -- Gotcha: compare the TEXT, not b:changedtick. Neovim bumps the tick
  -- when a write clears 'modified', so the tick moves on every successful write.
  local before = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  -- Plain :write, never :write! (see the header). No :lockmarks: the '< and '>
  -- marks must follow a reflow so that the selection can be rebuilt from them.
  local ok, err = pcall(vim.api.nvim_buf_call, buf, function()
    vim.cmd("write")
  end)
  local reflowed = vim.api.nvim_buf_is_valid(buf)
    and not vim.deep_equal(before, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  if not ok then
    local msg = tostring(err):gsub("^Vim%(%a+%):", "")
    log.warn("form: flush failed", { buf = buf, err = msg })
    return false, msg, reflowed
  end
  if vim.bo[buf].modified then
    -- Gotcha: a plain :write of a file buffer that returns without an error but
    -- leaves the buffer modified was declined at Neovim's "The file has been changed
    -- since reading it!!!" prompt; failures (E45, E212, ...) raise an error instead.
    -- Neovim keeps no read-time mtime we could compare (and :checktime would reset
    -- it). TODO(roadmap): the file-safety layer's disk record will replace this check.
    if vim.uv.fs_stat(vim.api.nvim_buf_get_name(buf)) ~= nil then
      return false, "conflict", reflowed
    end
    return false, "the write did not happen", reflowed
  end
  local disk = M.disk_state(buf)
  if disk == "changed" or disk == "deleted" then
    return false, "the file on disk differs after the write", reflowed
  end
  return true, nil, reflowed
end

-- ---------------------------------------------------------------------------
-- Capture at keypress
-- ---------------------------------------------------------------------------

---A label for a buffer that is not a file. Pure apart from reading options.
---@param buf integer
---@return string
local function buffer_label(buf)
  local bt = vim.bo[buf].buftype
  local name = vim.api.nvim_buf_get_name(buf)
  if bt == "terminal" then
    return "terminal"
  end
  if name == "" then
    return "[No Name]"
  end
  return "[" .. vim.fs.basename(name) .. "]"
end

---@param buf integer
---@return RexBridgeCapture
local function base_capture(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  local is_file = vim.bo[buf].buftype == "" and name ~= ""
  local path = nil
  if is_file then
    path = vim.uv.fs_realpath(name) or vim.fs.normalize(vim.fn.fnamemodify(name, ":p"))
  end
  ---@type RexBridgeCapture
  local cap = {
    kind = "line",
    force_text = false,
    buf = buf,
    is_file = is_file,
    path = path,
    label = buffer_label(buf),
    l1 = 1,
    l2 = 1,
    line_count = vim.api.nvim_buf_line_count(buf),
    lines = {},
    filetype = vim.bo[buf].filetype,
    modified = vim.bo[buf].modified,
    tick = vim.api.nvim_buf_get_changedtick(buf),
  }
  if is_file and not cap.modified then
    cap.disk = M.disk_state(buf)
  end
  return cap
end

---Capture the visual selection. Call it from an x-mode key while Visual mode is
---still on (a Lua callback mapping runs in Visual mode); it leaves Visual mode.
---@param force_text boolean
---@return RexBridgeCapture|nil cap
---@return string|nil err
function M.capture_selection(force_text)
  local vmode = vim.fn.mode()
  if vmode ~= "v" and vmode ~= "V" and vmode ~= "\22" then
    return nil, "no visual selection"
  end
  local p1 = vim.fn.getpos("v")
  local p2 = vim.fn.getpos(".")
  local ok, region = pcall(vim.fn.getregion, p1, p2, { type = vmode })
  -- Leave Visual mode in Neovim (this sets '< and '>). Nothing goes to Claude.
  vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
  if not ok then
    return nil, "cannot read the selection: " .. tostring(region)
  end
  local buf = vim.api.nvim_get_current_buf()
  local cap = base_capture(buf)
  cap.kind = "selection"
  cap.vmode = vmode
  cap.force_text = force_text
  cap.l1 = math.min(p1[2], p2[2])
  cap.l2 = math.max(p1[2], p2[2])
  -- Gotcha: a charwise selection that ends past the end of the line (v$) includes
  -- the line break, and getregion() then returns one extra "" item.
  if vmode == "v" and #region > cap.l2 - cap.l1 + 1 and region[#region] == "" then
    table.remove(region)
  end
  cap.lines = region
  if vmode == "V" then
    cap.covers_all = cap.l1 == 1 and cap.l2 == cap.line_count
  elseif vmode == "v" then
    cap.covers_all = vim.deep_equal(region, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  else
    cap.covers_all = false
  end
  return cap, nil
end

---Capture for a normal-mode key: the current file (<leader>aa) or the current line
---(<leader>at).
---@param kind "file"|"line"
---@return RexBridgeCapture
function M.capture_normal(kind)
  local buf = vim.api.nvim_get_current_buf()
  local cap = base_capture(buf)
  local row = vim.api.nvim_win_get_cursor(0)[1]
  cap.kind = kind
  cap.force_text = kind == "line"
  cap.l1 = row
  cap.l2 = row
  cap.lines = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)
  return cap
end

---After a flush that changed the buffer (a BufWritePre formatter reflowed it),
---rebuild the selection from the marks Neovim kept up to date.
---@param cap RexBridgeCapture
local function rebuild_after_reflow(cap)
  local buf = cap.buf
  cap.line_count = vim.api.nvim_buf_line_count(buf)
  if cap.kind == "selection" then
    local m1 = vim.api.nvim_buf_get_mark(buf, "<")
    local m2 = vim.api.nvim_buf_get_mark(buf, ">")
    if m1[1] > 0 and m2[1] > 0 then
      cap.l1 = math.min(m1[1], m2[1])
      cap.l2 = math.min(math.max(m1[1], m2[1]), cap.line_count)
    end
  end
  cap.l2 = math.min(cap.l2, cap.line_count)
  cap.lines = vim.api.nvim_buf_get_lines(buf, cap.l1 - 1, cap.l2, false)
  log.info("form: the buffer changed while it was written; payload rebuilt", { buf = buf })
end

---The final form for a capture: rule(), with the flush when it asks for one.
---@param cap RexBridgeCapture
---@return RexBridgeFormRule
function M.decide(cap)
  local rule = M.rule(cap)
  if not rule.flush then
    return rule
  end
  local ok, reason, reflowed = M.flush(cap.buf)
  cap.flush = ok and "ok" or "failed"
  cap.flush_reason = reason
  cap.modified = vim.bo[cap.buf].modified
  cap.disk = M.disk_state(cap.buf)
  if reflowed then
    rebuild_after_reflow(cap)
  end
  -- A conflict and a written-but-different disk get their notice from rule().
  if not ok and reason ~= "conflict" and cap.modified and cap.kind == "selection" then
    local name = cap.path and vim.fs.basename(cap.path) or cap.label
    log.notify("warn", ("could not write %s (%s); sending the text instead"):format(name, reason or "?"))
  end
  if ok then
    -- Written and the disk matches: refer to it like any saved file.
    cap.modified = false
  end
  return M.rule(cap)
end

return M
