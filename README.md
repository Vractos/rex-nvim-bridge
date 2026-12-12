# rex-nvim-bridge

Select lines in Neovim and press `<leader>aa`: a reference such as
`@src/auth/session.ts#12-18` is pasted into Claude Code's prompt in another
[Rex](https://www.superlogical.com/rex) pane, as a draft you send yourself. The plugin
also opens Lazygit, a shell drawer and Claude as Rex panels.

[![CI](https://github.com/Vractos/rex-nvim-bridge/actions/workflows/ci.yml/badge.svg)](https://github.com/Vractos/rex-nvim-bridge/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Neovim >= 0.10](https://img.shields.io/badge/Neovim-%3E%3D%200.10-57A143?logo=neovim&logoColor=white)](https://neovim.io)

<p align="center">
  <img src="docs/assets/hero.jpg" alt="Claude gets a draft. You press Enter. A Rex window in 3D: lines 12-18 lift out of Neovim, the keys leader a a, and the draft @src/auth/session.ts#12-18 lifted in Claude Code's prompt, with a Lazygit panel floating above" width="100%">
</p>

## What it does

- **Send as a draft.** Select lines and press `<leader>aa`, and Claude's prompt gets a
  reference such as `@src/app.lua#41-45` with no Enter after it, so you read it and
  submit it yourself.
- **Checked before it types.** If Claude is not at its prompt or is waiting for your
  permission, nothing is typed and the text is held for `:RexBridge retry`.
- **Pick and jump.** `<leader>as` picks which Claude in your Rex session gets your
  sends, and `<leader>aj` jumps to it, even in a hidden panel or another tab.
- **Statusline badge.** A lualine component shows the target's state, such as
  `claude: api working` or `claude: api needs you`.
- **Rex panels.** Lazygit, a shell drawer and Claude open as Rex floats, with optional
  Cmd keys that work anywhere in Rex.

<p align="center">
  <img src="docs/assets/features.jpg" alt="Feature grid. Panels on a key: Lazygit, Claude and a shell drawer as Rex floats, with opt-in Cmd keys. Send as a draft: lines 12-18 become @src/auth/session.ts#12-18 in Claude's prompt. Pick and jump: the Claude agents picker. Built-in health check. Checked before it types: a Not sent message and :RexBridge retry. Claude in your statusline: lualine badge states." width="100%">
</p>

Short reference: [docs/cheatsheet.md](docs/cheatsheet.md).

## Requirements

- macOS
- [Rex](https://www.superlogical.com/rex), the terminal by Superlogical. Tested with
  Rex API revision 31. The `rex` CLI must be on your `PATH`.
- Neovim 0.10 or newer, running **inside a Rex pane**
- [Claude Code](https://docs.anthropic.com/en/docs/claude-code) (`claude`)
- Optional: [Lazygit](https://github.com/jesseduffield/lazygit) (Lazygit panel),
  [lualine.nvim](https://github.com/nvim-lualine/lualine.nvim) (badge),
  [which-key.nvim](https://github.com/folke/which-key.nvim) (names the `<leader>a`
  group "agent"), [snacks.nvim](https://github.com/folke/snacks.nvim) (Lazygit outside
  Rex)

## Installation

The project has three parts. Steps 1 and 2 are required; step 3 is optional.

| Part | Files | Runs in |
|---|---|---|
| Neovim plugin | `lua/rex-bridge/`, `plugin/rex-bridge.lua` | each Neovim |
| Rex module | `rex/rex_bridge.lua`, `rex/rex_bridge/`, loaded by `rex/snippet.lua` | the Rex server (from `~/.config/rex/init.lua`) |
| Lazygit overlay | `lazygit/bridge.yml` | Lazygit inside the Rex panel only |

### 1. The Neovim plugin

#### lazy.nvim

Create `~/.config/nvim/lua/plugins/rex-bridge.lua` (LazyVim) or add the spec to your
plugin list:

```lua
return {
  {
    "Vractos/rex-nvim-bridge",
    lazy = false, -- setup() is cheap and makes no Rex call; outside Rex it sets no keys
    opts = {},
    -- Optional example: Lazygit as a Rex panel. Outside Rex this opens Snacks.lazygit.
    keys = {
      { "<leader>gg", function() require("rex-bridge").panel("lazygit") end, desc = "Lazygit (Rex panel)" },
    },
  },
  -- Optional: the Claude badge in lualine.
  {
    "nvim-lualine/lualine.nvim",
    optional = true,
    opts = function(_, opts)
      opts.sections = opts.sections or {}
      -- Plain lualine has no lualine_x in opts: keep its default components.
      opts.sections.lualine_x = opts.sections.lualine_x or { "encoding", "fileformat", "filetype" }
      table.insert(opts.sections.lualine_x, 1, require("rex-bridge").statusline())
    end,
  },
}
```

Do not set `name =` in this spec. lazy.nvim installs the plugin in a folder named after
`name`, and the Rex snippet (step 2) looks for it in
`~/.local/share/nvim/lazy/rex-nvim-bridge`. The folder must be named `rex-nvim-bridge`.
For a local clone, use `dir = "/path/to/rex-nvim-bridge"` and point the snippet at that
path.

The `<leader>gg` key is an example. In LazyVim it replaces LazyVim's own Lazygit key on
`<leader>gg`; `<leader>gG` stays LazyVim's.

#### Other plugin managers

Put the repository on Neovim's runtimepath, then call `setup()` from your config:

```lua
require("rex-bridge").setup({})
```

The plugin does nothing until `setup()` runs. In this case the folder is not in lazy.nvim's
directory, so tell the Rex snippet where it is (step 2).

#### Check it

Restart Neovim **inside a Rex pane** and run `:RexBridge status`. It shows whether the
Rex features are on, the event stream, the target Claude, the Claudes in this session
and the keys that were set. Outside Rex the plugin loads but sets no `<leader>a` key,
starts no process and writes no log line; `:RexBridge status` says why.

### 2. The Rex snippet

The Rex module adds the actions the plugin calls (`bridge_status`, `bridge_panel`,
`bridge_focus`). You load it by appending `rex/snippet.lua` to your Rex config. Nothing
in this project edits your config for you.

The snippet finds the plugin in `$REX_NVIM_BRIDGE_DIR` when that is set in the Rex
server's environment, else in `~/.local/share/nvim/lazy/rex-nvim-bridge`. If the plugin
is somewhere else, edit the line marked `EDIT ME` after you append the snippet. A wrong
path does not break `init.lua`: `bridge_status` then fails with
`rex-nvim-bridge not found at <path>`.

Run these from the plugin folder (for lazy.nvim: `cd ~/.local/share/nvim/lazy/rex-nvim-bridge`):

```sh
cp ~/.config/rex/init.lua ~/.config/rex/init.lua.bak     # 1. back up
draft="$(mktemp)"                                         # 2. check a draft first
cp ~/.config/rex/init.lua "$draft"
cat rex/snippet.lua >> "$draft"
rex config check "$draft"                                 #    expect no warning
rm "$draft"
cat rex/snippet.lua >> ~/.config/rex/init.lua             # 3. append
rex config reload                                         # 4. reload (no restart)
rex do -s "$REX_BLOCK" -b "$REX_BLOCK" bridge_status      # 5. {"ok":true,"version":"0.1.0","protocol":1}
```

If `rex config check` prints a warning on the snippet's `rex.set` line, the module did
not load; the warning says why (most often the path). If the module fails to load, the
rest of your `init.lua` still works, and `bridge_status` shows the error.

Do not run `rex config reload` while a bridge action is running: that action then
fails with `conflict`. Run it again when the action is done.

`:checkhealth rex-bridge` also calls `bridge_status`.

**Undo:** in `~/.config/rex/init.lua`, delete everything from the
`-- >>> rex-nvim-bridge v…` line to the `-- <<< rex-nvim-bridge` line, then run
`rex config reload`.

### 3. Optional: Cmd keys in Rex

By default the Rex module binds no key. To bind the panel keys, change one line inside
the `rex-nvim-bridge` block of `~/.config/rex/init.lua`:

```lua
    require("rex_bridge").setup({ keys = true })
```

(it was `require("rex_bridge").setup()`), then run `rex config reload` (not while a
bridge action runs). `rex keymap` then lists the four keys:

| Key | What it does |
|---|---|
| `Cmd+L` | Lazygit panel: show / hide. Opens in the git root of the focused pane. |
| `Shift+Cmd+L` | Lazygit: switch between floating and side panel (remembered). |
| `Cmd+U` | Shell drawer: show / hide. |
| `Cmd+I` | Claude panel: show / hide. Starts `claude` the first time. |

These keys work anywhere in Rex, not only in Neovim.

**Undo:** put back `require("rex_bridge").setup()` and run `rex config reload`. Open
panels stay as normal floats.

## Usage

### Quick start

In Neovim inside a Rex pane, with Claude running in another pane of the same tab:

1. `:RexBridge check` shows what a send would do now, and types nothing. Expect
   `SEND` (Claude idle, prompt in INSERT) or `GA, then paste`.
2. Select two lines with `V` and press `<leader>aa`. Claude's prompt now ends with
   `@path#a-b ` (with a space after it). Read it, then press Enter in Claude, or clear
   the draft.
3. `<leader>aA` does the same and moves you to Claude.

### Keys

All keys are under a prefix, `<leader>a` by default (see
[Configuration](#configuration)). They are set only when Neovim runs inside a Rex
pane.

| Default key | Mode | What it does | `<Plug>` mapping |
|---|---|---|---|
| `<leader>aa` | Visual | Send the selection; the form is chosen for you (below) | `<Plug>(RexBridgeSend)` |
| `<leader>aa` | Normal | Send a reference to the current file: `@src/app.lua` | `<Plug>(RexBridgeSend)` |
| `<leader>aA` | Normal, Visual | Same as `<leader>aa`, then jump to that Claude | `<Plug>(RexBridgeSendJump)` |
| `<leader>at` | Normal, Visual | Send the exact text as a code block (Normal: the current line) | `<Plug>(RexBridgeSendText)` |
| `<leader>as` | Normal | Agent picker: choose which Claude to send to | `<Plug>(RexBridgePick)` |
| `<leader>aj` | Normal | Jump to the target Claude | `<Plug>(RexBridgeJump)` |

Inside Rex the `<Plug>` mappings are always set, also with `keymaps = false`, so you
can bind your own keys:

```lua
vim.keymap.set({ "n", "x" }, "<C-s>", "<Plug>(RexBridgeSend)")
```

A default key that another plugin already maps is left alone; `:RexBridge status`
lists it under "keys left alone (already mapped)".

**Picker** (`<leader>as`): a fresh scan, then a float. `1`-`9` or `Enter` choose the
target, `g` goes to that pane, `j`/`k` move, `q`/`Esc` close.

**Jump** (`<leader>aj`): with no target set, it uses the only Claude in this tab, else
the only one in the session, else it opens the picker. A hidden Claude panel is shown,
and Rex switches to another tab when needed.

### What a send looks like

Paths are relative to Claude's working directory (else `~/…`, else absolute).

- **Whole lines (`V`) of a saved file:** `@src/app.lua#41-45` (one line:
  `@src/app.lua#41`; all lines: `@src/app.lua`). An unsaved buffer is **written first**
  (`:write`), then referenced. If the write fails, the lines go as exact text with
  `(unsaved)` in the header. If the file changed on disk, Neovim asks "The file has
  been changed since reading it!!! Do you really want to write to it"; answer `n` and
  the lines go as exact text with `(unsaved, file changed on disk)` and a notice (`y`
  overwrites the other change).
- **A short piece of one line (`v`, up to 120 characters, no backtick):**
  ``src/app.lua:41 `text` ``
- **Anything else** (several lines charwise, blockwise, scratch or terminal buffers,
  `<leader>at`): a fenced code block with a `src/app.lua:41-45` header.
- **A file that changed on disk since Neovim read it:** the text as shown in Neovim,
  with a notice.

The reference form is configurable with `ref_style`.

### When a send is not safe

If Claude is waiting for your permission, does not show its prompt box, or has
bracketed paste off, **nothing is typed** and the text is **held**. One line says why:

```
Not sent: api is waiting for your permission · kept @src/app.lua#41-45 · nothing was typed in that pane · :RexBridge retry sends it, :RexBridge yank copies it
```

If the paste itself timed out or was killed, the text may already be in Claude's
prompt. Then the line starts with `Maybe sent:`, and `:RexBridge status` marks the item.
The first `:RexBridge retry` only asks you to check that pane; the next one sends.

Held text lives in this Neovim's memory only: it is gone when Neovim quits.

### Commands

| Command | What it does |
|---|---|
| `:RexBridge status` | Rex on/off, event stream, target, Claudes found, `send: idle, 0 queued, N held`, each held item, keys set. Works outside Rex and before `setup()`. |
| `:RexBridge pick` | Same as `<leader>as` |
| `:RexBridge jump` | Same as `<leader>aj` |
| `:RexBridge check` | Dry run: what a send would do now (SEND / GA / HOLD and why). Types nothing. |
| `:RexBridge retry` | Send all held text again (one message, full check) |
| `:RexBridge yank` | Copy the held text to the `+` and `"` registers |
| `:checkhealth rex-bridge` | Full health check (setup, files, Rex, Rex module) |

### Statusline

`require("rex-bridge").statusline()` returns a lualine component. It shows
`claude: api idle`, `working`, `needs you`, `done` or `error` for the target (or the
Claude it would pick), `claude: N agents`, `claude: none`, and `claude: api ?` while the
event stream is down and its 2-second poll fails. It is hidden outside Rex and makes no
Rex call when it redraws.

### Panels

From Neovim, `require("rex-bridge").panel(name)` shows the panel `"lazygit"`,
`"claude"` or `"shell"` (the `<leader>gg` example above). It opens in the git root of
the current buffer. Outside Rex only `"lazygit"` works, through `Snacks.lazygit`.

From a shell or a script:

```sh
rex do -s "$REX_BLOCK" -b "$REX_BLOCK" bridge_panel name=lazygit op=toggle   # name: lazygit|claude|shell
```

`op` is one of `toggle`, `show`, `hide`, `ensure`, `flip`, with an optional `cwd=DIR`.

**Hide** keeps the program running; showing the panel again brings it back as you left
it. **Close** means quitting the program; the panel goes away with it.

| Panel | Hide | Close |
|---|---|---|
| Lazygit | `q` or `Cmd+L` | `Ctrl+Q` (or `Ctrl+C`) |
| Claude | `Cmd+I` | `/exit` in Claude |
| Shell drawer | `Cmd+U` | `exit` (or `Ctrl+D`) |

**Lazygit config.** The Lazygit panel runs
`lazygit --use-config-file "<your config.yml>,<plugin dir>/lazygit/bridge.yml"`. Your
config is found the way Lazygit finds it: the files in `LG_CONFIG_FILE` when that is
set, else the first that exists of `$CONFIG_DIR/config.yml`,
`$XDG_CONFIG_HOME/lazygit/config.yml`, `~/.config/lazygit/config.yml` and
`~/Library/Application Support/lazygit/config.yml`. The Rex server's environment
counts, not your shell's. Your file is never changed.

Lazygit does not merge lists across these files. So **inside the panel**, the
`customCommands` of `bridge.yml` (`q` hides the panel) replace your own
`customCommands`. Lazygit outside the panel is not affected. `bridge.yml` also moves
quit to `Ctrl+Q` and turns off `Q`.

## Configuration

The same reference is in Neovim's help: `:help rex-bridge`
([doc/rex-bridge.txt](doc/rex-bridge.txt)).

`setup()` options, with their defaults:

```lua
require("rex-bridge").setup({
  log_level = "info",      -- "debug" | "info" | "warn" | "error"
  lock_stale_ms = 5000,    -- a send lock older than this is stale (1..60000)
  ref_style = "at_range",  -- "at_range" | "at_file_plus_lines" | "plain"
  keymaps = true,          -- true: keys under <leader>a; false: no keys; { prefix = "<leader>c" }: keys under another prefix
})
```

| Option | What it does |
|---|---|
| `log_level` | Minimum level written to `stdpath("log")/rex-bridge.log`. The log is renamed to `rex-bridge.log.1` once it is over 1 MiB. |
| `lock_stale_ms` | Two Neovims never type into the same Claude at once: each send takes a lock file. A lock older than this is treated as left over. |
| `ref_style` | The reference form for whole lines: `@p#41-45` (`at_range`), `@p (lines 41-45)` (`at_file_plus_lines`) or `p:41-45` (`plain`). |
| `keymaps` | `true`, `false` or `{ prefix = "<leader>c" }`. The `<Plug>` mappings are set in every case. |

An unknown option or a wrong value is an error: `setup()` reports it, and
`:RexBridge status` shows it.

Lua API: `require("rex-bridge").setup(opts)`, `.panel(name)`, `.statusline()`,
`.status()` and `.VERSION`.

### Rex module options

In the snippet's `require("rex_bridge").setup({...})` line:

| Option | Default | What it does |
|---|---|---|
| `keys` | `false` | Bind `Cmd+L`, `Shift+Cmd+L`, `Cmd+U` and `Cmd+I` (see [step 3](#3-optional-cmd-keys-in-rex)). |
| `test_actions` | `false` | For the project's own test suite only. |
| `key_probe` | `false` | For the project's own test suite only. |

With a bad option the module does not load, and `bridge_status` says why.

## Health check and troubleshooting

Start with `:RexBridge status`, then `:checkhealth rex-bridge`.

| Symptom | Cause and fix |
|---|---|
| `<leader>a` + `a` starts insert mode | The plugin is not loaded. Neovim sees no `<leader>a…` key, the leader times out, and `a` is Neovim's own "append". Add the spec from step 1, restart Neovim inside a Rex pane, and check with `:RexBridge status`. |
| `:RexBridge status` says `Rex features are off (REX_BLOCK is not set: not in a Rex pane)` | Neovim does not run inside a Rex pane. The keys are set only there. |
| `REX_BLOCK is set but rex is not on PATH` | Put the `rex` CLI on your `PATH`. |
| A default key does nothing | Another plugin maps it. `:RexBridge status` lists it under "keys left alone". Use another `prefix` or map a `<Plug>` mapping. |
| `:checkhealth` warns `Rex add-on not loaded` | The Rex snippet is not installed or not loaded. Do step 2. |
| `bridge_status` fails with `rex-nvim-bridge not found at <path>` | The snippet's path is wrong. Set `REX_NVIM_BRIDGE_DIR` in the Rex server's environment or edit the `EDIT ME` line, then `rex config reload`. |
| `<leader>aj` says `Rex has no bridge_focus action yet` | Your Rex server loaded an older module. Run `rex config reload` when no bridge action is running. |
| A bridge action fails with `conflict` | `rex config reload` ran while it was running. Run the action again. |
| `Not sent: …` | Claude was not ready. Nothing was typed. Use `:RexBridge retry`, or `:RexBridge yank` to copy the text. |
| `Maybe sent: …` | The paste may have reached Claude. Check that pane before `:RexBridge retry`. |
| Your Lazygit custom commands are missing in the panel | Expected: the panel's `customCommands` replace yours (see [Panels](#panels)). |
| After a Rex restart, the Lazygit panel shows a plain shell | Lazygit does not resume. The next panel call closes that panel and starts Lazygit again, but only when the panel is the one pane of its float. A float you split is never closed; the reason goes to `rex.log`. |
| `<leader>gg` outside Rex says Snacks is not loaded | Outside Rex the Lazygit panel needs snacks.nvim. |

**Logs:**

- Neovim side: `stdpath("log")/rex-bridge.log` (usually
  `~/.local/state/nvim/rex-bridge.log`)
- Rex side: `~/.local/state/rex-nvim-bridge/rex.log`

**Files the bridge writes** (all in `~/.local/state/rex-nvim-bridge`, owner-only):

| File | What it holds |
|---|---|
| `target-<block uuid>.json` | The target Claude of each Neovim pane. Files older than 14 days are removed a few seconds after Neovim starts. |
| `locks/<block uuid>` | Send locks, so two Neovims never type into the same Claude at once. |
| `rex.log` | The Rex module's log. |
| `rex-state.json` | The saved Lazygit mode (float or side). |

You can delete this directory when no send is running. Neovim then forgets its target
Claude, and the Lazygit panel goes back to its default mode.

## How it works

The three parts talk only through the `rex` CLI and Rex actions:

- **Neovim plugin.** Inside Rex, each Neovim runs one `rex events` process (stopped
  when Neovim exits) and keeps a cache of the Claudes in the Rex session. The badge
  and the picker read that cache. When the event stream is down, it falls back to a
  2-second poll.
- **Rex module.** Runs inside the Rex server. It defines `bridge_status`,
  `bridge_panel` and `bridge_focus`, and binds keys only with `keys = true`.
- **Lazygit overlay.** `lazygit/bridge.yml`, applied on top of your config inside the
  panel only.

A send is typed into Claude's prompt as one bracketed paste. **Nothing is submitted
for you:** Enter and Esc are never sent, and the pasted text never ends with a line
break (a reference ends with a space instead). Before the paste, fresh Rex reads check
that Claude runs in that pane, is not waiting for you, shows its prompt box and has
bracketed paste on. If Claude Code uses vim mode and its prompt is in NORMAL mode, the
plugin types `GA` once (go to the end of the draft, INSERT mode), checks that the draft
did not change, then pastes. `GA` is the only key ever typed. To know whether vim mode
is on, the plugin reads `~/.claude/settings.json` and `~/.claude.json` (read-only).

## Limitations and roadmap

- **macOS only, and Rex only.** It uses the Rex CLI and Rex's server API (tested with
  API revision 31). It does not work in other terminals.
- **Held text is in memory only.** It is lost when Neovim quits.

Not built yet:

- File safety when Claude edits a file that is open in Neovim
- Opening a file from the Lazygit panel (`e`) in the Neovim you came from, and a key to
  go back from Claude to Neovim
- A float for held text, with keys to retry, copy or go to Claude
- Starting Claude from Neovim when none is running
- Sending a shell's output to Claude

Not yet checked against a real Claude (the tests use a stub Claude). Reports are
welcome on:

- Claude in vim NORMAL mode with a short draft: a reference should land at the end of
  the draft with no lost character, also while Claude works.
- Whether Claude reads only lines 3-5 for `@src/x.ts#3-5`. If not, try another
  `ref_style`.
- Whether the pane's foreground process stays Claude while it runs a Bash tool.
- Whether a paste that starts with `/` or `!` switches Claude's mode at an empty
  prompt (the plugin already puts `File ` in front of such a paste).

## Uninstall

1. **Rex module:** in `~/.config/rex/init.lua`, delete everything from the
   `-- >>> rex-nvim-bridge v…` line to the `-- <<< rex-nvim-bridge` line, then run
   `rex config reload`.
2. **Neovim plugin:** delete the plugin spec (and the lualine part, and `<leader>gg` if
   you added it), restart Neovim, and run `:Lazy clean` (or remove the folder with your
   plugin manager).
3. **Files:** delete `~/.local/state/rex-nvim-bridge` and the Neovim log
   (`stdpath("log")/rex-bridge.log` and `rex-bridge.log.1`).

## Development

See [CONTRIBUTING.md](CONTRIBUTING.md). The unit tests run headless with plenary.nvim:

```sh
scripts/test.sh
```

## License

MIT. See [LICENSE](LICENSE).

## Disclaimer

rex-nvim-bridge is an independent community project. It is not affiliated with,
endorsed by, or sponsored by Superlogical (Rex) or Anthropic (Claude, Claude Code). All
trademarks belong to their owners.
