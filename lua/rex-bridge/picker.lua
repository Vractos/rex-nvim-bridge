-- rex-bridge.picker: the agent picker. An own small float, not vim.ui.select, so
-- these keys work: 1-9 choose, g go to that pane, j/k move, Enter choose, q/Esc
-- close (Esc is a Neovim key in our own float here; nothing is sent to Claude).
--
-- A fresh agents.scan() runs first. Choosing a row sets the target (how = "picked").
-- A Claude that exited is listed but cannot be chosen.
-- TODO(roadmap): a "+ Start a new Claude" row will be added to the picker.

local agents = require("rex-bridge.agents")
local log = require("rex-bridge.log")
local target = require("rex-bridge.target")

---@class RexBridgePickerOpts
---@field on_choose? fun(t: RexBridgeTarget)  after the target is set (a waiting send continues)
---@field on_go? fun(agent: RexBridgeAgent)   `g`: go to that pane (jump.lua)
---@field on_cancel? fun()  closed without a choice (q, Esc, leaving the float, `g`, a scan
---                         error or no Claude), so a send waiting on the picker can finish

---@class RexBridgePickerState
---@field buf integer
---@field win integer
---@field rows RexBridgeAgent[]
---@field opts RexBridgePickerOpts
---@field chosen boolean  a row was chosen: closing is not a cancel

local M = {}

---@type RexBridgePickerState|nil
local open_state = nil

---~ for $HOME. Pure.
---@param path string|nil
---@return string
function M.short_path(path)
  if type(path) ~= "string" or path == "" then
    return "?"
  end
  local home = vim.env.HOME
  if home ~= nil and home ~= "" and (path == home or path:sub(1, #home + 1) == home .. "/") then
    return "~" .. path:sub(#home + 1)
  end
  return path
end

---Where the agent is (the picker's last column). Pure.
---@param agent RexBridgeAgent
---@return string
function M.where(agent)
  local parts = { agent.same_tab and "this tab" or ("tab " .. tostring(agent.tab)) }
  if agent.layer_kind == "floating" then
    table.insert(parts, agent.minimized and "panel (hidden)" or "panel")
  end
  if agent.tasks > 0 then
    table.insert(parts, agent.tasks == 1 and "1 task" or (agent.tasks .. " tasks"))
  end
  if agent.blocked_kind ~= nil then
    table.insert(parts, agent.blocked_kind)
  end
  return table.concat(parts, " · ")
end

---Format rows. Pure.
---@param list RexBridgeAgent[]
---@param target_block string|nil
---@return string[]
function M.format(list, target_block)
  ---@param a RexBridgeAgent
  ---@return string state
  ---@return string cwd
  local function columns(a)
    if a.claude then
      return a.shown, M.short_path(a.cwd)
    end
    return "Claude exited", ""
  end
  local name_w, state_w, cwd_w = 4, 4, 4
  for _, a in ipairs(list) do
    local state, cwd = columns(a)
    name_w = math.max(name_w, vim.fn.strdisplaywidth(a.name))
    state_w = math.max(state_w, #state)
    cwd_w = math.max(cwd_w, vim.fn.strdisplaywidth(cwd))
  end
  local lines = {}
  for i, a in ipairs(list) do
    local key = i <= 9 and tostring(i) or " "
    local mark = a.block_id == target_block and "*" or " "
    local state, cwd = columns(a)
    table.insert(
      lines,
      ("%s%s %s  %s  %s  %s"):format(
        key,
        mark,
        a.name .. string.rep(" ", name_w - vim.fn.strdisplaywidth(a.name)),
        state .. string.rep(" ", math.max(0, state_w - #state)),
        cwd .. string.rep(" ", math.max(0, cwd_w - vim.fn.strdisplaywidth(cwd))),
        M.where(a)
      )
    )
  end
  return lines
end

---@param opts RexBridgePickerOpts|nil
local function cancelled(opts)
  if opts ~= nil and opts.on_cancel ~= nil then
    opts.on_cancel()
  end
end

local function close()
  local s = open_state
  open_state = nil
  if s == nil then
    return
  end
  if vim.api.nvim_win_is_valid(s.win) then
    vim.api.nvim_win_close(s.win, true)
  end
  if vim.api.nvim_buf_is_valid(s.buf) then
    vim.api.nvim_buf_delete(s.buf, { force = true })
  end
  if not s.chosen then
    cancelled(s.opts)
  end
end

---@param s RexBridgePickerState
---@param index integer
local function choose(s, index)
  local agent = s.rows[index]
  if agent == nil then
    return
  end
  if not agent.claude then
    log.notify("warn", ("Claude exited in %s; it cannot be chosen"):format(agent.name))
    return
  end
  s.chosen = true
  close()
  if not target.set(agent, "picked") then
    cancelled(s.opts) -- target.set notified the reason
    return
  end
  log.notify("info", ("Target: %s"):format(agent.name))
  local t = target.get()
  if s.opts.on_choose ~= nil and t ~= nil then
    s.opts.on_choose(t)
  end
end

---@param s RexBridgePickerState
local function go(s)
  local row = vim.api.nvim_win_get_cursor(s.win)[1]
  local agent = s.rows[row]
  if agent == nil then
    return
  end
  close()
  if s.opts.on_go ~= nil then
    s.opts.on_go(agent)
  end
end

---@param s RexBridgePickerState
local function map_keys(s)
  local function map(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = s.buf, nowait = true, silent = true })
  end
  for i = 1, 9 do
    map(tostring(i), function()
      choose(s, i)
    end)
  end
  map("<CR>", function()
    choose(s, vim.api.nvim_win_get_cursor(s.win)[1])
  end)
  map("g", function()
    go(s)
  end)
  map("q", close)
  map("<Esc>", close)
  -- j/k are Neovim's own motions in the float; nothing to map.
end

---Show the float with these rows. Exposed for tests.
---@param list RexBridgeAgent[]
---@param opts RexBridgePickerOpts|nil
---@return RexBridgePickerState|nil
function M.show(list, opts)
  close()
  local t = target.get()
  local lines = M.format(list, t and t.block_id or nil)
  local width = 20
  for _, line in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(line) + 2)
  end
  width = math.min(width, math.max(20, vim.o.columns - 4))
  local height = math.max(1, math.min(#lines, vim.o.lines - 4))
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "rexbridge_picker"
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = "rounded",
    title = " Claude agents: 1-9 choose · g go · q close ",
    title_pos = "center",
  })
  vim.wo[win].cursorline = true
  ---@type RexBridgePickerState
  local s = { buf = buf, win = win, rows = list, opts = opts or {}, chosen = false }
  open_state = s
  map_keys(s)
  vim.api.nvim_create_autocmd("WinLeave", {
    buffer = buf,
    once = true,
    callback = function()
      -- Deferred, and only for this picker: show() closes an open picker before it
      -- opens the next one, and that close fires this WinLeave. A plain
      -- vim.schedule(close) would then close the NEW picker.
      vim.schedule(function()
        if open_state == s then
          close()
        end
      end)
    end,
  })
  return s
end

---Scan, then open the picker. With no Claude in the session it says so.
---TODO(roadmap): offering to start a new Claude will replace that message.
---@param opts RexBridgePickerOpts|nil
function M.open(opts)
  agents.scan(function(list, err)
    if list == nil then
      log.notify("error", ("cannot list Claudes (%s): %s"):format(err and err.code or "?", err and err.msg or "?"))
      cancelled(opts)
      return
    end
    if #list == 0 then
      log.notify("info", "No Claude runs in this Rex session")
      cancelled(opts)
      return
    end
    M.show(list, opts)
  end)
end

---@return boolean
function M.is_open()
  return open_state ~= nil
end

M.close = close

return M
