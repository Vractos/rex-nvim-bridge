-- rex-bridge.command: `:RexBridge status|pick|jump|check|retry|yank`.
--
-- `status` reads caches only (no Rex call) and works outside Rex too, so it can say
-- why the keys are missing. `check` runs the pre-send guard for the target and shows
-- its decision without typing anything (a dry run). `retry` and `yank` act on held
-- text, which is kept in memory only for now.
-- TODO(roadmap): a "Not sent" float for held text (go to Claude, try again, copy)
-- will replace `retry` and `yank`.

local log = require("rex-bridge.log")

local M = {}

M.NAME = "RexBridge"
M.SUBCOMMANDS = { "status", "pick", "jump", "check", "retry", "yank" }
M.DESC = "rex-bridge: status, pick, jump, check, retry, yank"

---The status lines. Pure apart from reading the module caches.
---@return string[]
function M.status_lines()
  local bridge = require("rex-bridge")
  local s = bridge.status()
  local lines = {}
  if not s.setup_done then
    return { "rex-bridge: setup() has not run" }
  end
  if #s.config_errors > 0 then
    table.insert(lines, "rex-bridge: invalid setup() options: " .. table.concat(s.config_errors, "; "))
    return lines
  end
  if s.rex == nil or not s.rex.enabled then
    table.insert(lines, ("rex-bridge: Rex features are off (%s)"):format(s.rex and s.rex.reason or "unknown"))
    table.insert(lines, "keys: none (the keys and the <Plug>(RexBridge*) mappings are set only inside a Rex pane)")
    return lines
  end
  local watch = require("rex-bridge.watch")
  local agents = require("rex-bridge.agents")
  local target = require("rex-bridge.target")
  local picker = require("rex-bridge.picker")
  local state, poll_ok = watch.status()
  table.insert(lines, ("rex-bridge: Rex features on (%s)"):format(s.rex.block))
  local poll = state == "down" and (", last poll " .. (poll_ok == nil and "none" or (poll_ok and "ok" or "failed")))
    or ""
  table.insert(lines, ("event stream: %s%s"):format(state, poll))
  local t = target.get()
  if t == nil then
    table.insert(lines, "target: none")
  else
    table.insert(lines, ("target: %s (%s, pid %d, %s)"):format(t.label, t.block_id, t.pid, t.how))
  end
  local list = agents.list()
  if not agents.scanned() then
    table.insert(lines, "agents: not scanned yet")
  elseif #list == 0 then
    table.insert(lines, "agents: none in this session")
  else
    table.insert(lines, "agents:")
    for _, line in ipairs(picker.format(list, t and t.block_id or nil)) do
      table.insert(lines, "  " .. line)
    end
  end
  local send = require("rex-bridge.send")
  local queued, busy = send.pending()
  local held = send.held()
  table.insert(lines, ("send: %s, %d queued, %d held"):format(busy and "busy" or "idle", queued, #held))
  for _, item in ipairs(held) do
    -- unsure: the failed attempt may have delivered it (send.retry asks first).
    local maybe = item.unsure and " (may already be in Claude's prompt)" or ""
    table.insert(lines, ("  held %s: %s%s"):format(item.src, item.reason, maybe))
  end
  if s.keys == nil then
    table.insert(lines, "keys: off (setup option keymaps = false); the <Plug>(RexBridge*) mappings are set")
  else
    table.insert(lines, "keys: " .. (#s.keys.set > 0 and table.concat(s.keys.set, ", ") or "none"))
    if #s.keys.skipped > 0 then
      table.insert(lines, "keys left alone (already mapped): " .. table.concat(s.keys.skipped, ", "))
    end
  end
  return lines
end

---Run one subcommand ("" means status).
---@param sub string
function M.run(sub)
  if sub == "" or sub == "status" then
    local lines = M.status_lines()
    local chunks = {}
    for i, line in ipairs(lines) do
      table.insert(chunks, { line .. (i < #lines and "\n" or "") })
    end
    vim.api.nvim_echo(chunks, true, {})
    return
  end
  if not vim.tbl_contains(M.SUBCOMMANDS, sub) then
    log.notify("error", ("unknown subcommand %q (%s)"):format(sub, table.concat(M.SUBCOMMANDS, ", ")))
    return
  end
  if not require("rex-bridge.rex").is_configured() then
    log.notify("warn", "Rex features are off: " .. sub .. " needs a Rex pane (see :RexBridge status)")
    return
  end
  if sub == "pick" then
    require("rex-bridge.jump").pick()
  elseif sub == "jump" then
    require("rex-bridge.jump").to_target()
  elseif sub == "check" then
    require("rex-bridge.send").check()
  elseif sub == "retry" then
    require("rex-bridge.send").retry()
  elseif sub == "yank" then
    require("rex-bridge.send").yank()
  end
end

---Complete a subcommand name. Pure.
---@param arg_lead string
---@return string[]
function M.complete(arg_lead)
  return vim.tbl_filter(function(s)
    return s:find(arg_lead, 1, true) == 1
  end, M.SUBCOMMANDS)
end

---Create :RexBridge (again). nvim_create_user_command replaces an existing command
---of the same name, so this also replaces the one plugin/rex-bridge.lua defined.
function M.create()
  vim.api.nvim_create_user_command(M.NAME, function(cmd)
    M.run(vim.trim(cmd.args or ""))
  end, {
    nargs = "?",
    desc = M.DESC,
    complete = M.complete,
  })
end

return M
