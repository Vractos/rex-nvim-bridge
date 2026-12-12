# rex-nvim-bridge cheat sheet

Full documentation: [README](../README.md).

## Rex keys (opt-in; work anywhere in Rex, not only in Neovim)

These keys are off by default. Turn them on with
`require("rex_bridge").setup({ keys = true })` in the Rex snippet, then run
`rex config reload` (see the README, "Optional: Cmd keys in Rex").

| Key | What it does |
|---|---|
| `Cmd+L` | Lazygit panel: show / hide. Opens in the git root of the focused pane. |
| `Shift+Cmd+L` | Lazygit: switch between floating and side panel (remembered). |
| `Cmd+I` | Claude panel: show / hide. Starts Claude the first time. |
| `Cmd+U` | Shell drawer: show / hide. |

**Hide** keeps the program running; the same key brings it back as you left it.
**Close** = quit the program inside the panel; the panel goes away with it:

| Panel | Hide | Close |
|---|---|---|
| Lazygit | `q` or `Cmd+L` | `Ctrl+Q` (or `Ctrl+C`) |
| Claude | `Cmd+I` | `/exit` in Claude (or `Ctrl+C` twice on an empty prompt) |
| Shell | `Cmd+U` | `exit` (or `Ctrl+D`) |

## Neovim keys (only when Neovim runs inside a Rex pane)

Sending puts text in Claude's input box as a **draft**. Enter is never pressed: you
read it and press Enter yourself.

The prefix is `<leader>a` by default. `setup({ keymaps = { prefix = "<leader>c" } })`
moves these keys under another prefix; `keymaps = false` sets none.

| Key | Mode | What it does |
|---|---|---|
| `<leader>aa` | Visual | Send the selection. Whole lines become a reference: `@src/app.lua#41-45` |
| `<leader>aa` | Normal | Send a reference to the current file: `@src/app.lua` |
| `<leader>aA` | Normal / Visual | Same as `<leader>aa`, then jump to Claude |
| `<leader>at` | Normal / Visual | Send the **exact text** in a code block, not a reference (Normal: current line) |
| `<leader>aj` | Normal | Jump to Claude (shows a hidden Claude panel, switches tab if needed) |
| `<leader>as` | Normal | Pick which Claude to send to (see the picker keys below) |

A key another plugin already maps is left alone; `:RexBridge status` lists it. You can
always map your own keys to `<Plug>(RexBridgeSend)`, `<Plug>(RexBridgeSendJump)`,
`<Plug>(RexBridgeSendText)`, `<Plug>(RexBridgePick)` and `<Plug>(RexBridgeJump)`.

Picker keys: `1`-`9` or `Enter` choose the target, `g` goes to that Claude, `j`/`k`
move, `q`/`Esc` close.

What form a selection gets:
- whole lines (`V`) → `@file#41-45` (an unsaved file is saved first)
- a short piece of one line (`v`) → ``file:41 `text` ``
- anything else, or `<leader>at` → a fenced code block with a `file:41-45` header

### Example key you add yourself: `<leader>gg`

The plugin sets no `<leader>gg`. The README's lazy.nvim spec shows how to add it:

```lua
keys = {
  { "<leader>gg", function() require("rex-bridge").panel("lazygit") end, desc = "Lazygit (Rex panel)" },
},
```

It shows the Lazygit panel in the git root of the current buffer; outside Rex it
opens `Snacks.lazygit`. In LazyVim it replaces LazyVim's `<leader>gg`; `<leader>gG`
stays LazyVim's own Lazygit.

## When a send is not safe

If Claude is waiting for your permission, does not show its prompt box, or bracketed
paste is off, **nothing is typed** and the text is held. A line tells you why.
If the line starts with `Maybe sent:`, the paste may have reached Claude anyway: check
that pane first. The first `:RexBridge retry` then only reminds you; the second sends.
Held text is kept in memory only: it is gone when Neovim quits.

| Command | What it does |
|---|---|
| `:RexBridge retry` | Send the held text again |
| `:RexBridge yank` | Copy the held text to the `+` and `"` registers |
| `:RexBridge check` | Dry run: what a send would do now (SEND / GA / HOLD). Types nothing |

## Other commands

| Command | What it does |
|---|---|
| `:RexBridge status` | Rex on/off, which Claude is the target, Claudes found, held text, keys set |
| `:RexBridge pick` | Same as `<leader>as` |
| `:RexBridge jump` | Same as `<leader>aj` |
| `:checkhealth rex-bridge` | Full health check |

Statusline (lualine): `claude: api idle | working | needs you | done | error`,
`claude: N agents`, or `claude: none`. A `?` means the event stream is down.

## From a shell

```sh
rex do -s "$REX_BLOCK" -b "$REX_BLOCK" bridge_panel name=lazygit op=toggle   # also: claude, shell; op=show|hide|flip
rex do -s "$REX_BLOCK" -b "$REX_BLOCK" bridge_status                         # is the Rex module loaded?
```

Logs: `~/.local/state/rex-nvim-bridge/rex.log` (Rex side) and
`~/.local/state/nvim/rex-bridge.log` (Neovim side, `stdpath("log")`).
